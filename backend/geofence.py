import hashlib
import math
import secrets
from datetime import datetime, timedelta, timezone

from fastapi import APIRouter, Depends, HTTPException
from pydantic import BaseModel, Field

from auth import get_current_user, require_role
from database import get_connection

router = APIRouter(tags=["Geofenced Attendance"])


class ActivateSessionRequest(BaseModel):
    latitude: float = Field(ge=-90, le=90)
    longitude: float = Field(ge=-180, le=180)
    radius_m: float = Field(ge=20, le=500)
    duration_minutes: int = Field(ge=1, le=240)


class StudentCheckInRequest(BaseModel):
    enrollment_no: str = Field(min_length=1, max_length=50)
    code: str = Field(min_length=6, max_length=6)
    latitude: float = Field(ge=-90, le=90)
    longitude: float = Field(ge=-180, le=180)
    accuracy_m: float = Field(gt=0, le=100)


def utc_now():
    return datetime.now(timezone.utc)


def to_iso(value):
    return value.isoformat()


def parse_time(value):
    return datetime.fromisoformat(value)


def hash_code(session_id, code):
    raw = f"{session_id}:{code}".encode("utf-8")
    return hashlib.sha256(raw).hexdigest()


def distance_in_metres(lat1, lon1, lat2, lon2):
    """Calculate the Haversine distance between two GPS coordinates."""
    earth_radius = 6_371_000
    phi1 = math.radians(lat1)
    phi2 = math.radians(lat2)
    delta_phi = math.radians(lat2 - lat1)
    delta_lambda = math.radians(lon2 - lon1)

    a = (
        math.sin(delta_phi / 2) ** 2
        + math.cos(phi1) * math.cos(phi2) * math.sin(delta_lambda / 2) ** 2
    )
    return earth_radius * 2 * math.atan2(math.sqrt(a), math.sqrt(1 - a))


# ---------- Faculty endpoints ----------

@router.post("/sessions/{session_id}/activate")
def activate_session(
    session_id: str,
    request: ActivateSessionRequest,
    user=Depends(require_role("faculty")),
):
    """Activate a session with a lecture-hall geofence and 6-digit code."""
    now = utc_now()
    expires = now + timedelta(minutes=request.duration_minutes)

    code = f"{secrets.randbelow(1_000_000):06d}"
    code_hash = hash_code(session_id, code)

    connection = get_connection()

    try:
        session = connection.execute(
            "SELECT session_id FROM sessions WHERE session_id = ?",
            (session_id,),
        ).fetchone()

        if not session:
            raise HTTPException(
                status_code=404,
                detail="Session not found. Create the session first.",
            )

        connection.execute(
            """
            INSERT INTO session_geofences (
                session_id, latitude, longitude, radius_m,
                starts_at, expires_at, active, code_hash
            )
            VALUES (?, ?, ?, ?, ?, ?, 1, ?)
            ON CONFLICT(session_id) DO UPDATE SET
                latitude = excluded.latitude,
                longitude = excluded.longitude,
                radius_m = excluded.radius_m,
                starts_at = excluded.starts_at,
                expires_at = excluded.expires_at,
                active = 1,
                code_hash = excluded.code_hash
            """,
            (
                session_id,
                request.latitude,
                request.longitude,
                request.radius_m,
                to_iso(now),
                to_iso(expires),
                code_hash,
            ),
        )

        connection.commit()

        return {
            "message": "Attendance session activated",
            "session_id": session_id,
            "attendance_code": code,
            "starts_at": to_iso(now),
            "expires_at": to_iso(expires),
            "radius_m": request.radius_m,
        }

    except HTTPException:
        raise
    except Exception:
        connection.rollback()
        raise
    finally:
        connection.close()


@router.post("/sessions/{session_id}/close")
def close_session(
    session_id: str,
    user=Depends(require_role("faculty")),
):
    """Close an active geofenced attendance session."""
    connection = get_connection()

    try:
        result = connection.execute(
            """
            UPDATE session_geofences
            SET active = 0
            WHERE session_id = ? AND active = 1
            """,
            (session_id,),
        )
        connection.commit()

        if result.rowcount == 0:
            raise HTTPException(
                status_code=404,
                detail="No active geofenced session found.",
            )

        return {
            "message": "Attendance session closed",
            "session_id": session_id,
        }
    finally:
        connection.close()


@router.get("/sessions/active")
def get_active_sessions(user=Depends(get_current_user)):
    """List currently active geofenced sessions without exposing codes or GPS."""
    now = utc_now()
    connection = get_connection()

    try:
        rows = connection.execute(
            """
            SELECT
                g.session_id,
                s.course_code,
                g.starts_at,
                g.expires_at,
                g.radius_m
            FROM session_geofences g
            JOIN sessions s ON s.session_id = g.session_id
            WHERE g.active = 1
            ORDER BY g.starts_at DESC
            """
        ).fetchall()

        active_sessions = []
        for row in rows:
            starts = parse_time(row["starts_at"])
            expires = parse_time(row["expires_at"])
            if starts <= now < expires:
                active_sessions.append(dict(row))

        return {"active_sessions": active_sessions}
    finally:
        connection.close()


@router.get("/sessions/{session_id}/status")
def get_session_status(session_id: str):
    """Return public session information without revealing its code or GPS centre."""
    connection = get_connection()

    try:
        row = connection.execute(
            """
            SELECT session_id, radius_m, starts_at, expires_at, active
            FROM session_geofences
            WHERE session_id = ?
            """,
            (session_id,),
        ).fetchone()

        if not row:
            raise HTTPException(
                status_code=404,
                detail="Geofenced session not found.",
            )

        now = utc_now()
        expires = parse_time(row["expires_at"])
        starts = parse_time(row["starts_at"])

        is_open = bool(row["active"]) and starts <= now < expires

        return {
            "session_id": row["session_id"],
            "active": is_open,
            "starts_at": row["starts_at"],
            "expires_at": row["expires_at"],
            "radius_m": row["radius_m"],
        }
    finally:
        connection.close()


@router.get("/sessions/{session_id}/summary")
def get_checkin_summary(
    session_id: str,
    user=Depends(require_role("faculty")),
):
    """Faculty view of students who checked in."""
    connection = get_connection()

    try:
        session = connection.execute(
            "SELECT session_id FROM sessions WHERE session_id = ?",
            (session_id,),
        ).fetchone()

        if not session:
            raise HTTPException(status_code=404, detail="Session not found.")

        rows = connection.execute(
            """
            SELECT
                c.enrollment_no,
                s.name,
                s.branch,
                c.checked_in_at,
                c.distance_m,
                c.accuracy_m
            FROM student_checkins c
            JOIN students s ON s.enrollment_no = c.enrollment_no
            WHERE c.session_id = ?
            ORDER BY s.roster_order, c.enrollment_no
            """,
            (session_id,),
        ).fetchall()

        return {
            "session_id": session_id,
            "total_checkins": len(rows),
            "checkins": [dict(row) for row in rows],
        }
    finally:
        connection.close()


# ---------- Student endpoint ----------

@router.post("/sessions/{session_id}/check-in")
def student_check_in(
    session_id: str,
    request: StudentCheckInRequest,
    user=Depends(require_role("student")),
):
    """Verify student's own enrollment number, 6-digit code, session time, and GPS."""
    now = utc_now()
    submitted_enrollment = request.enrollment_no.strip()
    authenticated_enrollment = (user.get("enrollment_no") or "").strip()

    if not authenticated_enrollment:
        raise HTTPException(
            status_code=403,
            detail="Student account has no linked enrollment number.",
        )

    if submitted_enrollment != authenticated_enrollment:
        raise HTTPException(
            status_code=403,
            detail="You must enter your own enrollment number.",
        )

    connection = get_connection()

    try:
        session = connection.execute(
            "SELECT * FROM session_geofences WHERE session_id = ?",
            (session_id,),
        ).fetchone()

        if not session:
            raise HTTPException(
                status_code=404,
                detail="This attendance session does not exist.",
            )

        starts = parse_time(session["starts_at"])
        expires = parse_time(session["expires_at"])

        if not session["active"] or not (starts <= now < expires):
            raise HTTPException(
                status_code=403,
                detail="This attendance session is not currently open.",
            )

        supplied_hash = hash_code(session_id, request.code)
        if not secrets.compare_digest(supplied_hash, session["code_hash"]):
            raise HTTPException(
                status_code=403,
                detail="Incorrect attendance code.",
            )

        student = connection.execute(
            """
            SELECT enrollment_no
            FROM students
            WHERE enrollment_no = ? AND is_active = 1
            """,
            (submitted_enrollment,),
        ).fetchone()

        if not student:
            raise HTTPException(
                status_code=404,
                detail="Student not found or inactive.",
            )

        distance = distance_in_metres(
            request.latitude,
            request.longitude,
            session["latitude"],
            session["longitude"],
        )

        if distance > session["radius_m"]:
            raise HTTPException(
                status_code=403,
                detail="You are outside the permitted attendance area.",
            )

        if request.accuracy_m > 50:
            raise HTTPException(
                status_code=400,
                detail="Location accuracy is too low. Try again in a clearer location.",
            )

        existing = connection.execute(
            """
            SELECT enrollment_no
            FROM student_checkins
            WHERE session_id = ? AND enrollment_no = ?
            """,
            (session_id, submitted_enrollment),
        ).fetchone()

        if existing:
            raise HTTPException(
                status_code=409,
                detail="Attendance has already been recorded for this session.",
            )

        connection.execute(
            """
            INSERT INTO student_checkins (
                session_id, enrollment_no, checked_in_at,
                distance_m, accuracy_m, status
            )
            VALUES (?, ?, ?, ?, ?, 'present')
            """,
            (
                session_id,
                submitted_enrollment,
                to_iso(now),
                round(distance, 2),
                round(request.accuracy_m, 2),
            ),
        )

        connection.commit()

        return {
            "message": "Attendance successfully recorded",
            "session_id": session_id,
            "enrollment_no": submitted_enrollment,
            "status": "present",
            "checked_in_at": to_iso(now),
        }

    except HTTPException:
        raise
    except Exception:
        connection.rollback()
        raise
    finally:
        connection.close()