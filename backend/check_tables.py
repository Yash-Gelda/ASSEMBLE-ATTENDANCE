import sqlite3
from pathlib import Path

# Get the database from the same folder as this Python file
DB_PATH = Path(__file__).resolve().parent / "assemble.db"

print("Database location:", DB_PATH)
print("Database exists:", DB_PATH.exists())

connection = sqlite3.connect(DB_PATH)

tables = connection.execute("""
    SELECT name
    FROM sqlite_master
    WHERE type = 'table'
""").fetchall()

print("\nTables in database:")
for table in tables:
    print(table[0])

records = connection.execute("""
    SELECT device_id, seq, session_id, enrollment_no, status
    FROM attendance_marks
    WHERE session_id = 'TEST-CONFLICT-01'
""").fetchall()

print("\nAttendance records:")
for record in records:
    print(record)

sessions = connection.execute("""
    SELECT * FROM sessions
    WHERE session_id = 'TEST-CONFLICT-01'
""").fetchall()

print("\nTest session:")
for session in sessions:
    print(tuple(session))
all_records = connection.execute("""
    SELECT device_id, seq, session_id, enrollment_no, status
    FROM attendance_marks
""").fetchall()

print("\nAll attendance records:")
for record in all_records:
    print(tuple(record))
connection.close()
