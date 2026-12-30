import os
import hashlib
import hmac
import secrets
from datetime import datetime, timedelta, timezone

from jose import jwt, JWTError
from fastapi import APIRouter, HTTPException, Depends, Header
from pydantic import BaseModel, EmailStr, Field

from database import get_connection

router = APIRouter(prefix="/auth", tags=["Authentication"])

SECRET_KEY = os.environ.get("ASSEMBLE_SECRET_KEY")
if not SECRET_KEY:
    raise RuntimeError("Set ASSEMBLE_SECRET_KEY before starting the server")

ALGORITHM = "HS256"
ADMIN_KEY = os.environ.get("ASSEMBLE_ADMIN_KEY")


def hash_password(password: str):
    salt = secrets.token_bytes(16)
    hashed = hashlib.pbkdf2_hmac("sha256", password.encode(), salt, 310000)
    return salt.hex() + "$" + hashed.hex()


def verify_password(password: str, stored: str):
    salt_hex, hash_hex = stored.split("$")
    salt = bytes.fromhex(salt_hex)
    new_hash = hashlib.pbkdf2_hmac("sha256", password.encode(), salt, 310000)
    return hmac.compare_digest(new_hash.hex(), hash_hex)


class StudentRegister(BaseModel):
    name: str = Field(min_length=2, max_length=100)
    enrollment_no: str = Field(min_length=1, max_length=50)
    password: str = Field(min_length=8, max_length=128)


class FacultyRegister(BaseModel):
    name: str = Field(min_length=2, max_length=100)
    email: EmailStr
    password: str = Field(min_length=8, max_length=128)


class LoginRequest(BaseModel):
    identifier: str
    password: str


def create_token(account):
    payload = {
        "sub": str(account["account_id"]),
        "role": account["role"],
        "exp": datetime.now(timezone.utc) + timedelta(hours=12),
    }
    return jwt.encode(payload, SECRET_KEY, algorithm=ALGORITHM)


@router.post("/register/student")
def register_student(data: StudentRegister):
    conn = get_connection()

    try:
        enrollment = data.enrollment_no.strip()
        student = conn.execute(
            """SELECT enrollment_no, name FROM students
               WHERE enrollment_no = ? AND is_active = 1""",
            (enrollment,),
        ).fetchone()

        if not student:
            raise HTTPException(400, "Enrollment number not found in roster")

        exists = conn.execute(
            "SELECT account_id FROM accounts WHERE enrollment_no = ?",
            (enrollment,),
        ).fetchone()

        if exists:
            raise HTTPException(409, "Account already exists")

        conn.execute(
            """INSERT INTO accounts
               (name, enrollment_no, password_hash, role, status, created_at)
               VALUES (?, ?, ?, 'student', 'approved', ?)""",
            (
                student["name"],
                enrollment,
                hash_password(data.password),
                datetime.now(timezone.utc).isoformat(),
            ),
        )
        conn.commit()

        return {"message": "Student registered successfully"}

    finally:
        conn.close()


@router.post("/register/faculty")
def register_faculty(data: FacultyRegister):
    conn = get_connection()

    try:
        conn.execute("BEGIN IMMEDIATE")
        email = data.email.strip().lower()
        faculty = conn.execute(
            """SELECT email, name FROM faculty_roster
               WHERE email = ? AND is_active = 1""",
            (email,),
        ).fetchone()

        if not faculty:
            raise HTTPException(
                400, "Faculty email not found in approved faculty list"
            )

        exists = conn.execute(
            "SELECT account_id FROM accounts WHERE email = ?",
            (email,),
        ).fetchone()

        if exists:
            raise HTTPException(409, "Account already exists")

        conn.execute(
            """INSERT INTO accounts
               (name, email, password_hash, role, status, created_at)
               VALUES (?, ?, ?, 'faculty', 'approved', ?)""",
            (
                faculty["name"],
                email,
                hash_password(data.password),
                datetime.now(timezone.utc).isoformat(),
            ),
        )
        conn.commit()

        return {
            "message": "Faculty registered successfully. You can now log in."
        }

    finally:
        conn.close()


@router.post("/login")
def login(data: LoginRequest):
    conn = get_connection()

    try:
        identifier = data.identifier.strip()
        account = conn.execute(
            """SELECT * FROM accounts
               WHERE enrollment_no = ? OR email = ?""",
            (identifier, identifier.lower()),
        ).fetchone()

        if not account or not verify_password(data.password, account["password_hash"]):
            raise HTTPException(401, "Invalid credentials")

        if account["status"] != "approved":
            raise HTTPException(403, "Account is not approved")

        return {
            "access_token": create_token(account),
            "token_type": "bearer",
            "role": account["role"],
            "name": account["name"],
            "enrollment_no": account["enrollment_no"],
            "email": account["email"],
        }

    finally:
        conn.close()


def get_current_user(authorization: str = Header(None)):
    if not authorization or not authorization.startswith("Bearer "):
        raise HTTPException(401, "Authentication required")

    token = authorization.split(" ", 1)[1]

    try:
        payload = jwt.decode(token, SECRET_KEY, algorithms=[ALGORITHM])
        account_id = int(payload["sub"])
    except (JWTError, ValueError, KeyError):
        raise HTTPException(401, "Invalid or expired token")

    conn = get_connection()

    try:
        account = conn.execute(
            """SELECT account_id, name, email, enrollment_no, role, status
               FROM accounts WHERE account_id = ?""",
            (account_id,),
        ).fetchone()

        if not account or account["status"] != "approved":
            raise HTTPException(403, "Account not approved")

        return dict(account)

    finally:
        conn.close()


def require_role(role):
    def checker(user=Depends(get_current_user)):
        if user["role"] != role:
            raise HTTPException(403, "Permission denied")
        return user

    return checker


@router.post("/admin/approve-faculty/{account_id}")
def approve_faculty(account_id: int, x_admin_key: str = Header(None)):
    if not ADMIN_KEY or not x_admin_key or not secrets.compare_digest(x_admin_key, ADMIN_KEY):
        raise HTTPException(403, "Admin authorization required")

    conn = get_connection()

    try:
        result = conn.execute(
            """UPDATE accounts SET status = 'approved'
               WHERE account_id = ?
               AND role = 'faculty'
               AND status = 'pending'""",
            (account_id,),
        )
        conn.commit()

        if result.rowcount == 0:
            raise HTTPException(404, "Pending faculty account not found")

        return {"message": "Faculty approved"}

    finally:
        conn.close()