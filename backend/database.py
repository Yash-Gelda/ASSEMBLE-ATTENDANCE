import csv
import sqlite3
from pathlib import Path

DB_PATH = Path(__file__).resolve().parent / "assemble.db"


def get_connection():
    """Open a SQLite connection with dictionary-like rows and FK checks."""
    connection = sqlite3.connect(DB_PATH, timeout=30)
    connection.row_factory = sqlite3.Row
    connection.execute("PRAGMA foreign_keys = ON")
    connection.execute("PRAGMA busy_timeout = 30000")
    return connection


def initialize_database():
    """Create the database tables and migrate older tables."""
    connection = get_connection()

    try:
        connection.execute("""
            CREATE TABLE IF NOT EXISTS students (
                enrollment_no TEXT PRIMARY KEY,
                name TEXT NOT NULL,
                branch TEXT NOT NULL,
                roster_order INTEGER NOT NULL DEFAULT 0,
                is_active INTEGER NOT NULL DEFAULT 1
                    CHECK (is_active IN (0, 1))
            )
        """)

        connection.execute("""
            CREATE TABLE IF NOT EXISTS faculty_roster (
                email TEXT PRIMARY KEY,
                name TEXT NOT NULL,
                department TEXT NOT NULL DEFAULT '',
                is_active INTEGER NOT NULL DEFAULT 1
                    CHECK (is_active IN (0, 1))
            )
        """)

        student_columns = {
            row["name"]
            for row in connection.execute("PRAGMA table_info(students)").fetchall()
        }

        if "roster_order" not in student_columns:
            connection.execute("""
                ALTER TABLE students
                ADD COLUMN roster_order INTEGER NOT NULL DEFAULT 0
            """)

        if "is_active" not in student_columns:
            connection.execute("""
                ALTER TABLE students
                ADD COLUMN is_active INTEGER NOT NULL DEFAULT 1
                    CHECK (is_active IN (0, 1))
            """)

        connection.execute("""
            CREATE TABLE IF NOT EXISTS sessions (
                session_id TEXT PRIMARY KEY,
                course_code TEXT NOT NULL,
                created_at TEXT NOT NULL
            )
        """)

        connection.execute("""
            CREATE TABLE IF NOT EXISTS courses (
                course_code TEXT PRIMARY KEY,
                course_name TEXT NOT NULL,
                is_active INTEGER NOT NULL DEFAULT 1
                    CHECK (is_active IN (0, 1))
            )
        """)

        connection.execute("""
            CREATE TABLE IF NOT EXISTS course_enrollments (
                course_code TEXT NOT NULL,
                enrollment_no TEXT NOT NULL,
                roster_order INTEGER NOT NULL DEFAULT 0,
                is_active INTEGER NOT NULL DEFAULT 1
                    CHECK (is_active IN (0, 1)),
                PRIMARY KEY (course_code, enrollment_no),
                FOREIGN KEY (course_code) REFERENCES courses(course_code),
                FOREIGN KEY (enrollment_no) REFERENCES students(enrollment_no)
            )
        """)

        connection.execute("""
            INSERT OR IGNORE INTO courses (course_code, course_name)
            SELECT DISTINCT course_code, course_code
            FROM sessions
        """)

        connection.execute("""
            CREATE INDEX IF NOT EXISTS idx_course_enrollments_student
            ON course_enrollments(enrollment_no, is_active)
        """)

        connection.execute("""
            CREATE TABLE IF NOT EXISTS attendance_marks (
                device_id TEXT NOT NULL,
                seq INTEGER NOT NULL CHECK (seq >= 1),
                session_id TEXT NOT NULL,
                enrollment_no TEXT NOT NULL,
                status TEXT NOT NULL
                    CHECK (status IN ('present', 'absent', 'late')),
                marked_at TEXT NOT NULL,
                marked_by TEXT NOT NULL,
                PRIMARY KEY (device_id, seq),
                FOREIGN KEY (session_id) REFERENCES sessions(session_id),
                FOREIGN KEY (enrollment_no) REFERENCES students(enrollment_no)
            )
        """)

        # Migrate existing Checkpoint 1 attendance_marks table if needed
        marks_sql = connection.execute(
            "SELECT sql FROM sqlite_master WHERE type='table' AND name='attendance_marks'"
        ).fetchone()
        if marks_sql and "'late'" not in (marks_sql["sql"] or ""):
            connection.execute("PRAGMA foreign_keys = OFF")
            connection.execute("""
                CREATE TABLE attendance_marks_new (
                    device_id TEXT NOT NULL,
                    seq INTEGER NOT NULL CHECK (seq >= 1),
                    session_id TEXT NOT NULL,
                    enrollment_no TEXT NOT NULL,
                    status TEXT NOT NULL
                        CHECK (status IN ('present', 'absent', 'late')),
                    marked_at TEXT NOT NULL,
                    marked_by TEXT NOT NULL,
                    PRIMARY KEY (device_id, seq),
                    FOREIGN KEY (session_id) REFERENCES sessions(session_id),
                    FOREIGN KEY (enrollment_no) REFERENCES students(enrollment_no)
                )
            """)
            connection.execute("""
                INSERT INTO attendance_marks_new
                SELECT device_id, seq, session_id, enrollment_no, status, marked_at, marked_by
                FROM attendance_marks
            """)
            connection.execute("DROP TABLE attendance_marks")
            connection.execute("ALTER TABLE attendance_marks_new RENAME TO attendance_marks")
            connection.execute("PRAGMA foreign_keys = ON")

        connection.execute("""
            CREATE TABLE IF NOT EXISTS conflict_resolutions (
                session_id TEXT NOT NULL,
                enrollment_no TEXT NOT NULL,
                resolution TEXT NOT NULL
                    CHECK (resolution IN ('present', 'absent', 'late')),
                resolved_by TEXT NOT NULL,
                resolved_at TEXT NOT NULL,
                PRIMARY KEY (session_id, enrollment_no),
                FOREIGN KEY (session_id) REFERENCES sessions(session_id),
                FOREIGN KEY (enrollment_no) REFERENCES students(enrollment_no)
            )
        """)

        # Migrate existing Checkpoint 1 conflict_resolutions table if needed
        res_sql = connection.execute(
            "SELECT sql FROM sqlite_master WHERE type='table' AND name='conflict_resolutions'"
        ).fetchone()
        if res_sql and "'late'" not in (res_sql["sql"] or ""):
            connection.execute("PRAGMA foreign_keys = OFF")
            connection.execute("""
                CREATE TABLE conflict_resolutions_new (
                    session_id TEXT NOT NULL,
                    enrollment_no TEXT NOT NULL,
                    resolution TEXT NOT NULL
                        CHECK (resolution IN ('present', 'absent', 'late')),
                    resolved_by TEXT NOT NULL,
                    resolved_at TEXT NOT NULL,
                    PRIMARY KEY (session_id, enrollment_no),
                    FOREIGN KEY (session_id) REFERENCES sessions(session_id),
                    FOREIGN KEY (enrollment_no) REFERENCES students(enrollment_no)
                )
            """)
            connection.execute("""
                INSERT INTO conflict_resolutions_new
                SELECT session_id, enrollment_no, resolution, resolved_by, resolved_at
                FROM conflict_resolutions
            """)
            connection.execute("DROP TABLE conflict_resolutions")
            connection.execute("ALTER TABLE conflict_resolutions_new RENAME TO conflict_resolutions")
            connection.execute("PRAGMA foreign_keys = ON")

        connection.execute("""
            CREATE INDEX IF NOT EXISTS idx_marks_session_student_device_seq
            ON attendance_marks (
                session_id, enrollment_no, device_id, seq DESC
            )
        """)

        connection.execute("""
            CREATE INDEX IF NOT EXISTS idx_marks_student_session_device_seq
            ON attendance_marks (
                enrollment_no, session_id, device_id, seq DESC
            )
        """)

        connection.execute("""
            CREATE TABLE IF NOT EXISTS session_geofences (
                session_id TEXT PRIMARY KEY,
                latitude REAL NOT NULL,
                longitude REAL NOT NULL,
                radius_m REAL NOT NULL,
                starts_at TEXT NOT NULL,
                expires_at TEXT NOT NULL,
                active INTEGER NOT NULL DEFAULT 1
                    CHECK (active IN (0, 1)),
                code_hash TEXT NOT NULL,
                FOREIGN KEY (session_id) REFERENCES sessions(session_id)
            )
        """)

        connection.execute("""
            CREATE TABLE IF NOT EXISTS student_checkins (
                session_id TEXT NOT NULL,
                enrollment_no TEXT NOT NULL,
                checked_in_at TEXT NOT NULL,
                distance_m REAL NOT NULL,
                accuracy_m REAL NOT NULL,
                status TEXT NOT NULL DEFAULT 'present'
                    CHECK (status IN ('present')),
                PRIMARY KEY (session_id, enrollment_no),
                FOREIGN KEY (session_id) REFERENCES sessions(session_id),
                FOREIGN KEY (enrollment_no) REFERENCES students(enrollment_no)
            )
        """)

        connection.execute("""
            CREATE INDEX IF NOT EXISTS idx_checkins_session
            ON student_checkins(session_id)
        """)

        connection.execute("""
            CREATE TABLE IF NOT EXISTS accounts (
                account_id INTEGER PRIMARY KEY AUTOINCREMENT,
                name TEXT NOT NULL,
                email TEXT UNIQUE,
                enrollment_no TEXT UNIQUE,
                password_hash TEXT NOT NULL,
                role TEXT NOT NULL CHECK(role IN ('student', 'faculty')),
                status TEXT NOT NULL DEFAULT 'approved'
                    CHECK(status IN ('pending', 'approved', 'rejected')),
                created_at TEXT NOT NULL
            )
        """)

        connection.commit()

    except Exception:
        connection.rollback()
        raise

    finally:
        connection.close()


def import_roster(csv_path):
    """Import the current CSV roster in its original order."""
    csv_path = Path(csv_path)

    if not csv_path.is_file():
        raise FileNotFoundError(f"Roster file not found: {csv_path}")

    students = []
    seen = set()

    with csv_path.open("r", newline="", encoding="utf-8-sig") as file:
        reader = csv.DictReader(file)

        required_columns = {"enrollment_no", "name", "branch"}
        actual_columns = set(reader.fieldnames or [])

        if not required_columns.issubset(actual_columns):
            raise ValueError(
                "CSV must contain enrollment_no, name and branch columns"
            )

        for row_number, row in enumerate(reader, start=1):
            enrollment_no = (row.get("enrollment_no") or "").strip()
            name = (row.get("name") or "").strip()
            branch = (row.get("branch") or "").strip()

            if not enrollment_no or not name or not branch:
                raise ValueError(
                    f"Roster contains an empty required field on data row {row_number}"
                )

            if enrollment_no in seen:
                raise ValueError(
                    f"Duplicate enrollment number in CSV: {enrollment_no}"
                )

            seen.add(enrollment_no)
            students.append((enrollment_no, name, branch, len(students), 1))

    connection = get_connection()

    try:
        connection.execute("BEGIN IMMEDIATE")
        connection.execute("UPDATE students SET is_active = 0")

        connection.executemany("""
            INSERT INTO students (
                enrollment_no, name, branch, roster_order, is_active
            )
            VALUES (?, ?, ?, ?, ?)
            ON CONFLICT(enrollment_no) DO UPDATE SET
                name = excluded.name,
                branch = excluded.branch,
                roster_order = excluded.roster_order,
                is_active = 1
        """, students)

        connection.commit()

    except Exception:
        connection.rollback()
        raise

    finally:
        connection.close()

    return len(students)


def import_faculty_roster(csv_path):
    """Import approved faculty emails from a CSV file."""
    csv_path = Path(csv_path)
    if not csv_path.is_file():
        return 0

    rows = []
    with csv_path.open("r", newline="", encoding="utf-8-sig") as file:
        reader = csv.DictReader(file)
        for row in reader:
            email = (row.get("email") or "").strip().lower()
            name = (row.get("name") or "").strip()
            department = (row.get("department") or "").strip()
            if email and name:
                rows.append((email, name, department, 1))

    connection = get_connection()
    try:
        connection.execute("BEGIN IMMEDIATE")
        connection.execute("UPDATE faculty_roster SET is_active = 0")
        connection.executemany("""
            INSERT INTO faculty_roster (email, name, department, is_active)
            VALUES (?, ?, ?, ?)
            ON CONFLICT(email) DO UPDATE SET
                name = excluded.name,
                department = excluded.department,
                is_active = 1
        """, rows)
        connection.commit()
    except Exception:
        connection.rollback()
        raise
    finally:
        connection.close()

    return len(rows)


def import_course_roster(csv_path, course_code, course_name=None):
    """Import one course's roster without affecting other courses."""
    csv_path = Path(csv_path)
    course_code = course_code.strip()

    if not course_code:
        raise ValueError("Course code cannot be empty")

    if not csv_path.is_file():
        raise FileNotFoundError(f"Roster file not found: {csv_path}")

    students = []
    seen = set()

    with csv_path.open("r", newline="", encoding="utf-8-sig") as file:
        reader = csv.DictReader(file)
        required_columns = {"enrollment_no", "name", "branch"}

        if not required_columns.issubset(set(reader.fieldnames or [])):
            raise ValueError("CSV must contain enrollment_no, name and branch")

        for row_number, row in enumerate(reader, start=1):
            enrollment = (row.get("enrollment_no") or "").strip()
            name = (row.get("name") or "").strip()
            branch = (row.get("branch") or "").strip()

            if not enrollment or not name or not branch:
                raise ValueError(f"Empty field on CSV data row {row_number}")

            if enrollment in seen:
                raise ValueError(f"Duplicate enrollment number: {enrollment}")

            seen.add(enrollment)
            students.append((enrollment, name, branch, len(students)))

    connection = get_connection()

    try:
        connection.execute("BEGIN IMMEDIATE")

        connection.execute("""
            INSERT INTO courses (course_code, course_name)
            VALUES (?, ?)
            ON CONFLICT(course_code) DO UPDATE SET
                course_name = excluded.course_name,
                is_active = 1
        """, (course_code, course_name or course_code))

        connection.execute("""
            UPDATE course_enrollments
            SET is_active = 0
            WHERE course_code = ?
        """, (course_code,))

        for enrollment, name, branch, order in students:
            connection.execute("""
                INSERT INTO students (
                    enrollment_no, name, branch, is_active
                )
                VALUES (?, ?, ?, 1)
                ON CONFLICT(enrollment_no) DO UPDATE SET
                    name = excluded.name,
                    branch = excluded.branch,
                    is_active = 1
            """, (enrollment, name, branch))

            connection.execute("""
                INSERT INTO course_enrollments (
                    course_code, enrollment_no, roster_order, is_active
                )
                VALUES (?, ?, ?, 1)
                ON CONFLICT(course_code, enrollment_no) DO UPDATE SET
                    roster_order = excluded.roster_order,
                    is_active = 1
            """, (course_code, enrollment, order))

        connection.commit()

    except Exception:
        connection.rollback()
        raise

    finally:
        connection.close()

    return len(students)