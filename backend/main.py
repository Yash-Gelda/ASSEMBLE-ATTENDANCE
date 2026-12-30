from contextlib import asynccontextmanager
import csv
from datetime import datetime, timedelta, timezone
import io
import os
from pathlib import Path
from typing import Literal

from fastapi import Depends, FastAPI, HTTPException, Request, Response
from fastapi.encoders import jsonable_encoder
from fastapi.exceptions import RequestValidationError
from fastapi.responses import JSONResponse, StreamingResponse
from pydantic import BaseModel, Field, field_validator

from auth import require_role, router as auth_router
from database import (
    get_connection,
    import_faculty_roster,
    import_roster,
    initialize_database,
)
from geofence import router as geofence_router


# ---------------------------------------------------------------------------
# Request models and validation
# ---------------------------------------------------------------------------
VALID_STATUSES = {"present", "absent", "late"}


class SessionCreate(BaseModel):
    session_id: str = Field(min_length=1)
    course_code: str = Field(min_length=1)

    @field_validator("session_id", "course_code")
    @classmethod
    def strip_required_text(cls, value):
        value = value.strip()
        if not value:
            raise ValueError("Field cannot be empty")
        return value


class AttendanceMark(BaseModel):
    seq: int = Field(ge=1, strict=True)
    enrollment_no: str = Field(min_length=1)
    status: str = Field(min_length=1)
    marked_at: str = Field(min_length=1)
    marked_by: str = Field(min_length=1)
    code: str | None = None

    @field_validator("enrollment_no", "marked_by")
    @classmethod
    def strip_required_text(cls, value):
        value = value.strip()
        if not value:
            raise ValueError("Field cannot be empty")
        return value

    @field_validator("marked_at")
    @classmethod
    def validate_utc_timestamp(cls, value):
        value = value.strip()
        if not value:
            raise ValueError("marked_at cannot be empty")

        try:
            parsed = datetime.fromisoformat(value.replace("Z", "+00:00"))
        except ValueError:
            raise ValueError("marked_at must be an ISO 8601 timestamp")

        if parsed.tzinfo is None or parsed.utcoffset() != timedelta(0):
            raise ValueError("marked_at must include a UTC timezone")

        return value


class SyncRequest(BaseModel):
    device_id: str = Field(min_length=1)
    session_id: str = Field(min_length=1)
    marks: list[AttendanceMark]

    @field_validator("device_id", "session_id")
    @classmethod
    def strip_required_text(cls, value):
        value = value.strip()
        if not value:
            raise ValueError("Field cannot be empty")
        return value


class ConflictResolve(BaseModel):
    status: Literal["present", "absent", "late"]
    resolved_by: str = Field(min_length=1)

    @field_validator("resolved_by")
    @classmethod
    def strip_resolved_by(cls, value):
        value = value.strip()
        if not value:
            raise ValueError("resolved_by cannot be empty")
        return value


# ---------------------------------------------------------------------------
# Roster configuration and application startup
# ---------------------------------------------------------------------------

DEFAULT_ROSTER_PATH = (
    Path(__file__).resolve().parent.parent
    / "starter kit"
    / "roster.csv"
)

ROSTER_PATH = Path(
    os.getenv("ROSTER_CSV", str(DEFAULT_ROSTER_PATH))
)

DEFAULT_FACULTY_ROSTER_PATH = Path(__file__).resolve().parent / "faculty.csv"
FACULTY_ROSTER_PATH = Path(
    os.getenv("FACULTY_ROSTER_CSV", str(DEFAULT_FACULTY_ROSTER_PATH))
)


@asynccontextmanager
async def lifespan(app: FastAPI):
    initialize_database()
    total = import_roster(ROSTER_PATH)
    print(f"Successfully loaded {total} roster records.")
    faculty_total = import_faculty_roster(FACULTY_ROSTER_PATH)
    print(f"Successfully loaded {faculty_total} faculty roster records.")
    yield
    print("ASSEMBLE backend shutting down.")


app = FastAPI(lifespan=lifespan)
app.include_router(geofence_router)
app.include_router(auth_router)


@app.exception_handler(RequestValidationError)
async def validation_exception_handler(
    request: Request,
    exc: RequestValidationError
):
    return JSONResponse(
        status_code=400,
        content={
            "detail": "Invalid request",
            "errors": jsonable_encoder(exc.errors()),
        },
    )


def utc_now_iso():
    return (
        datetime.now(timezone.utc)
        .isoformat()
        .replace("+00:00", "Z")
    )


def get_final_device_claims(connection, session_id, enrollment_no=None):
    """Return the highest-sequence mark for each device and student."""
    query = """
        WITH ranked_marks AS (
            SELECT
                device_id,
                seq,
                session_id,
                enrollment_no,
                status,
                marked_at,
                marked_by,
                ROW_NUMBER() OVER (
                    PARTITION BY session_id, device_id, enrollment_no
                    ORDER BY seq DESC
                ) AS row_num
            FROM attendance_marks
            WHERE session_id = ?
    """
    params = [session_id]

    if enrollment_no is not None:
        query += " AND enrollment_no = ?"
        params.append(enrollment_no)

    query += """
        )
        SELECT
            device_id, seq, session_id, enrollment_no,
            status, marked_at, marked_by
        FROM ranked_marks
        WHERE row_num = 1
        ORDER BY enrollment_no, device_id
    """

    return connection.execute(query, params).fetchall()


# ---------------------------------------------------------------------------
# Basic endpoints
# ---------------------------------------------------------------------------

@app.get("/health")
def health():
    return {"status": "ok"}


@app.get("/roster")
def get_roster():
    connection = get_connection()

    try:
        students = connection.execute("""
            SELECT enrollment_no, name, branch
            FROM students
            WHERE is_active = 1
            ORDER BY roster_order ASC
        """).fetchall()

        return {
            "students": [dict(student) for student in students]
        }

    finally:
        connection.close()


# ---------------------------------------------------------------------------
# Session creation
# ---------------------------------------------------------------------------

@app.post("/sessions")
def create_session(data: SessionCreate, response: Response):
    connection = get_connection()

    try:
        connection.execute("BEGIN IMMEDIATE")

        existing_session = connection.execute(
            """
            SELECT session_id, course_code, created_at
            FROM sessions
            WHERE session_id = ?
            """,
            (data.session_id,),
        ).fetchone()

        if existing_session is not None:
            response.status_code = 200
            return dict(existing_session)

        created_at = utc_now_iso()

        connection.execute(
            """
            INSERT INTO sessions (session_id, course_code, created_at)
            VALUES (?, ?, ?)
            """,
            (data.session_id, data.course_code, created_at),
        )

        connection.commit()
        response.status_code = 201

        return {
            "session_id": data.session_id,
            "course_code": data.course_code,
            "created_at": created_at,
        }

    except Exception:
        connection.rollback()
        raise

    finally:
        connection.close()


# ---------------------------------------------------------------------------
# Attendance synchronization
# ---------------------------------------------------------------------------

@app.post("/sync")
def sync_attendance(data: SyncRequest):
    seen = set()

    for mark in data.marks:
        if mark.seq in seen:
            raise HTTPException(
                status_code=400,
                detail=f"Duplicate sequence number in request: {mark.seq}",
            )
        seen.add(mark.seq)

    connection = get_connection()

    accepted = []
    duplicates = []
    rejected = []

    try:
        connection.execute("BEGIN IMMEDIATE")

        session = connection.execute(
            "SELECT session_id FROM sessions WHERE session_id = ?",
            (data.session_id,),
        ).fetchone()

        if session is None:
            raise HTTPException(
                status_code=404,
                detail="Session not found",
            )

        for mark in data.marks:
            existing_mark = connection.execute(
                """
                SELECT seq
                FROM attendance_marks
                WHERE device_id = ? AND seq = ?
                """,
                (data.device_id, mark.seq),
            ).fetchone()

            if existing_mark is not None:
                duplicates.append(mark.seq)
                continue

            if mark.status not in VALID_STATUSES:
                rejected.append({
                    "seq": mark.seq,
                    "reason": "unknown status",
                })
                continue

            student = connection.execute(
                """
                SELECT enrollment_no
                FROM students
                WHERE enrollment_no = ? AND is_active = 1
                """,
                (mark.enrollment_no,),
            ).fetchone()

            if student is None:
                rejected.append({
                    "seq": mark.seq,
                    "reason": "Unknown enrollment number",
                })
                continue

            connection.execute(
                """
                INSERT INTO attendance_marks (
                    device_id, seq, session_id, enrollment_no,
                    status, marked_at, marked_by
                )
                VALUES (?, ?, ?, ?, ?, ?, ?)
                """,
                (
                    data.device_id,
                    mark.seq,
                    data.session_id,
                    mark.enrollment_no,
                    mark.status,
                    mark.marked_at,
                    mark.marked_by,
                ),
            )

            accepted.append(mark.seq)

        connection.commit()

        return {
            "accepted": accepted,
            "duplicates": duplicates,
            "rejected": rejected,
        }

    except Exception:
        connection.rollback()
        raise

    finally:
        connection.close()


# ---------------------------------------------------------------------------
# Conflict listing
# ---------------------------------------------------------------------------

@app.get("/sessions/{session_id}/conflicts")
def get_conflicts(session_id: str):
    connection = get_connection()

    try:
        session = connection.execute(
            "SELECT session_id FROM sessions WHERE session_id = ?",
            (session_id,),
        ).fetchone()

        if session is None:
            raise HTTPException(
                status_code=404,
                detail="Session not found",
            )

        final_marks = get_final_device_claims(connection, session_id)

        student_claims = {}

        for mark in final_marks:
            enrollment_no = mark["enrollment_no"]
            student_claims.setdefault(enrollment_no, []).append({
                "device_id": mark["device_id"],
                "seq": mark["seq"],
                "status": mark["status"],
                "marked_at": mark["marked_at"],
                "marked_by": mark["marked_by"],
            })

        resolutions = connection.execute(
            """
            SELECT enrollment_no, resolution, resolved_by, resolved_at
            FROM conflict_resolutions
            WHERE session_id = ?
            """,
            (session_id,),
        ).fetchall()

        resolution_map = {
            row["enrollment_no"]: dict(row)
            for row in resolutions
        }

        conflicts = []

        for enrollment_no, claims in student_claims.items():
            statuses = {claim["status"] for claim in claims}
            resolution = resolution_map.get(enrollment_no)

            if len(statuses) > 1 or resolution is not None:
                conflicts.append({
                    "enrollment_no": enrollment_no,
                    "resolved": resolution is not None,
                    "resolution": (
                        resolution["resolution"] if resolution else None
                    ),
                    "resolved_by": (
                        resolution["resolved_by"] if resolution else None
                    ),
                    "resolved_at": (
                        resolution["resolved_at"] if resolution else None
                    ),
                    "claims": claims,
                })

        return {
            "session_id": session_id,
            "conflicts": conflicts,
        }

    finally:
        connection.close()


# ---------------------------------------------------------------------------
# Faculty conflict resolution
# ---------------------------------------------------------------------------

@app.post("/sessions/{session_id}/conflicts/{enrollment_no}/resolve")
def resolve_conflict(
    session_id: str,
    enrollment_no: str,
    data: ConflictResolve,
):
    connection = get_connection()

    try:
        connection.execute("BEGIN IMMEDIATE")

        session = connection.execute(
            "SELECT session_id FROM sessions WHERE session_id = ?",
            (session_id,),
        ).fetchone()

        if session is None:
            raise HTTPException(
                status_code=404,
                detail="Session not found",
            )

        existing_resolution = connection.execute(
            """
            SELECT resolution, resolved_by, resolved_at
            FROM conflict_resolutions
            WHERE session_id = ? AND enrollment_no = ?
            """,
            (session_id, enrollment_no),
        ).fetchone()

        if existing_resolution is None:
            final_marks = get_final_device_claims(
                connection, session_id, enrollment_no
            )

            statuses = {mark["status"] for mark in final_marks}

            if len(statuses) <= 1:
                raise HTTPException(
                    status_code=404,
                    detail="Conflict not found",
                )

            resolved_at = utc_now_iso()

            connection.execute(
                """
                INSERT INTO conflict_resolutions (
                    session_id, enrollment_no, resolution,
                    resolved_by, resolved_at
                )
                VALUES (?, ?, ?, ?, ?)
                """,
                (
                    session_id,
                    enrollment_no,
                    data.status,
                    data.resolved_by,
                    resolved_at,
                ),
            )

            connection.commit()

            resolution = {
                "resolution": data.status,
                "resolved_by": data.resolved_by,
                "resolved_at": resolved_at,
            }

        else:
            resolution = dict(existing_resolution)

        current_claims = get_final_device_claims(
            connection, session_id, enrollment_no
        )

        claims = [
            {
                "device_id": mark["device_id"],
                "seq": mark["seq"],
                "status": mark["status"],
                "marked_at": mark["marked_at"],
                "marked_by": mark["marked_by"],
            }
            for mark in current_claims
        ]

        return {
            "session_id": session_id,
            "enrollment_no": enrollment_no,
            "resolved": True,
            "resolution": resolution["resolution"],
            "resolved_by": resolution["resolved_by"],
            "resolved_at": resolution["resolved_at"],
            "claims": claims,
        }

    except Exception:
        connection.rollback()
        raise

    finally:
        connection.close()


# ---------------------------------------------------------------------------
# Attendance report for a session
# ---------------------------------------------------------------------------

@app.get("/sessions/{session_id}/attendance")
def get_session_attendance(session_id: str):
    connection = get_connection()

    try:
        session = connection.execute(
            "SELECT session_id FROM sessions WHERE session_id = ?",
            (session_id,),
        ).fetchone()

        if session is None:
            raise HTTPException(
                status_code=404,
                detail="Session not found",
            )

        final_marks = get_final_device_claims(connection, session_id)

        student_claims = {}

        for mark in final_marks:
            enrollment_no = mark["enrollment_no"]
            student_claims.setdefault(enrollment_no, []).append(
                mark["status"]
            )

        resolutions = connection.execute(
            """
            SELECT enrollment_no, resolution
            FROM conflict_resolutions
            WHERE session_id = ?
            """,
            (session_id,),
        ).fetchall()

        resolution_map = {
            row["enrollment_no"]: row["resolution"]
            for row in resolutions
        }

        attendance = []

        for enrollment_no, claims in student_claims.items():
            if enrollment_no in resolution_map:
                final_status = resolution_map[enrollment_no]
            elif len(set(claims)) > 1:
                final_status = "unresolved"
            else:
                final_status = claims[0]

            attendance.append({
                "enrollment_no": enrollment_no,
                "status": final_status,
            })

        return {
            "session_id": session_id,
            "attendance": attendance,
        }

    finally:
        connection.close()


# ---------------------------------------------------------------------------
# Attendance history for an individual student
# ---------------------------------------------------------------------------

@app.get("/students/{enrollment_no}/attendance")
@app.get("/students/me/attendance")
def get_my_attendance(user=Depends(require_role("student"))):
    authenticated_enrollment = user["enrollment_no"]

    if not authenticated_enrollment:
        raise HTTPException(
            status_code=403,
            detail="Student account has no linked enrollment number",
        )

    connection = get_connection()

    try:
        student = connection.execute(
            """
            SELECT enrollment_no, name, branch
            FROM students
            WHERE enrollment_no = ? AND is_active = 1
            """,
            (authenticated_enrollment,),
        ).fetchone()

        if student is None:
            raise HTTPException(status_code=404, detail="Student not found")

        final_marks = connection.execute(
            """
            WITH ranked_marks AS (
                SELECT
                    session_id,
                    device_id,
                    seq,
                    status,
                    ROW_NUMBER() OVER (
                        PARTITION BY session_id, device_id
                        ORDER BY seq DESC
                    ) AS row_num
                FROM attendance_marks
                WHERE enrollment_no = ?
            )
            SELECT session_id, device_id, seq, status
            FROM ranked_marks
            WHERE row_num = 1
            """,
            (authenticated_enrollment,),
        ).fetchall()

        session_claims = {}
        for mark in final_marks:
            session_claims.setdefault(mark["session_id"], []).append(mark["status"])

        gps_marks = connection.execute(
            """
            SELECT session_id, status
            FROM student_checkins
            WHERE enrollment_no = ?
            """,
            (authenticated_enrollment,),
        ).fetchall()

        for mark in gps_marks:
            session_claims.setdefault(mark["session_id"], []).append(mark["status"])

        resolutions = connection.execute(
            """
            SELECT session_id, resolution
            FROM conflict_resolutions
            WHERE enrollment_no = ?
            """,
            (authenticated_enrollment,),
        ).fetchall()

        resolution_map = {row["session_id"]: row["resolution"] for row in resolutions}

        attendance = []
        for session_id, claims in session_claims.items():
            if session_id in resolution_map:
                final_status = resolution_map[session_id]
            elif len(set(claims)) > 1:
                final_status = "unresolved"
            else:
                final_status = claims[0]

            attendance.append({
                "session_id": session_id,
                "status": final_status,
            })

        attended_count = sum(1 for r in attendance if r["status"] == "present")

        total_row = connection.execute("SELECT COUNT(*) AS total FROM sessions").fetchone()
        total_sessions = max(total_row["total"] if total_row else 0, len(attendance))
        attendance_percentage = (
            round((attended_count / total_sessions) * 100, 1)
            if total_sessions > 0
            else 0.0
        )

        return {
            "student": {
                "enrollment_no": student["enrollment_no"],
                "name": student["name"],
                "branch": student["branch"],
            },
            "attendance": attendance,
            "attended_count": attended_count,
            "total_sessions": total_sessions,
            "attendance_percentage": attendance_percentage,
        }

    finally:
        connection.close()


# ---------------------------------------------------------------------------
# Export session attendance as CSV (Brownie Point — includes 'late')
# ---------------------------------------------------------------------------

@app.get("/sessions/{session_id}/export.csv")
def export_session_csv(session_id: str):
    data = get_session_attendance(session_id)

    output = io.StringIO()
    writer = csv.writer(output)
    writer.writerow(["session_id", "enrollment_no", "status"])
    for row in data["attendance"]:
        writer.writerow([session_id, row["enrollment_no"], row["status"]])

    output.seek(0)
    return StreamingResponse(
        iter([output.getvalue()]),
        media_type="text/csv",
        headers={
            "Content-Disposition": f'attachment; filename="{session_id}_attendance.csv"'
        },
    )