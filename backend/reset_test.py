
import sqlite3
from pathlib import Path

DB_PATH = Path(__file__).resolve().parent / "assemble.db"

connection = sqlite3.connect(DB_PATH)

try:
    connection.execute("PRAGMA foreign_keys = ON")

    # Delete any saved test conflict resolutions
    connection.execute("""
        DELETE FROM conflict_resolutions
        WHERE session_id = 'TEST-CONFLICT-01'
    """)

    # Delete attendance marks belonging to the test session
    connection.execute("""
        DELETE FROM attendance_marks
        WHERE session_id = 'TEST-CONFLICT-01'
    """)

    # Delete the test session itself
    connection.execute("""
        DELETE FROM sessions
        WHERE session_id = 'TEST-CONFLICT-01'
    """)

    connection.commit()
    print("Test session data cleaned successfully!")

except Exception:
    connection.rollback()
    raise

finally:
    connection.close()
