# ASSEMBLE — Offline-First & GPS Attendance System

**ASSEMBLE** is a full-stack attendance management application built with **Flutter** (frontend) and **FastAPI + SQLite** (backend). It supports **offline-first faculty attendance marking** (`present`, `late`, `absent`) with conflict resolution, **GPS geofenced live check-ins**, **roster-verified self-registration** for students and faculty, and **CSV export**.

---

## ✨ Key Features

### Faculty
- **Offline Attendance Marking**: Download the class roster once and mark students **Present**, **Late**, or **Absent** completely offline. Marks are queued safely in local SQLite (`assemble.db`) with unique `device_id` and monotonic `seq` numbers.
- **Pending Sync Banner & Queue**: Visual banner shows how many marks are waiting to sync with one-tap **Sync Now** and a dedicated **Pending Attendance Queue** screen.
- **Filter Chips**: Instantly filter students by `ALL`, `PRESENT`, `LATE`, `ABSENT`, or `UNMARKED`.
- **Conflict Resolution**: When multiple devices submit different statuses for the same student in a session, faculty can review claims and resolve them as `present`, `late`, or `absent`.
- **GPS Geofenced Attendance**: Start a live session using the device's GPS location as the lecture hall center (100m radius, 30-minute window) with:
  - 6-digit attendance code with **one-tap Copy**
  - **Live countdown timer** (`MM:SS remaining`)
  - **Auto-refresh (5s)** toggle on the live check-in summary dashboard
- **CSV Export**: Export session attendance records (including `late`) via `GET /sessions/{session_id}/export.csv`.

### Students
- **Self-Registration**: Students on the approved class roster (`students` table) can create their own account and set their own password (minimum 8 characters, securely hashed with PBKDF2-SHA256 + salt).
- **Dashboard Summary**: Displays an **Attendance Progress Ring** (color-coded green ≥ 75%, orange 60–74%, red < 60%) with **Present / Late / Absent** breakdown pills and full session history.
- **Live GPS Check-In**: Enter the Session ID, own Enrollment Number, and 6-digit code to verify presence inside the geofenced area.

### Security & Authentication
- **Roster-Verified Accounts**:
  - Students must exist in `students` (`roster.csv`).
  - Faculty must exist in `faculty_roster` (`faculty.csv`).
- **Role-Based Access Control (JWT)**: Endpoints are protected using `Bearer` JWT tokens (`student` vs. `faculty` roles).
- **In-App Server URL Configuration**: Configure the backend IP/URL directly from the Login screen's gear icon without rebuilding the app.

---

## 🛠️ Tech Stack

| Layer | Technology |
| :--- | :--- |
| **Frontend** | Flutter (Dart), Material 3 |
| **Local Storage** | `sqflite` (offline SQLite), `shared_preferences` (session & device ID) |
| **Location** | `geolocator` |
| **Backend** | Python, FastAPI, Uvicorn, Pydantic |
| **Database** | SQLite (`assemble.db`) with foreign keys & automatic migrations |
| **Auth** | JWT (`python-jose`), PBKDF2-SHA256 password hashing |

---

## 📁 Project Structure

```text
ASSEMBLE/
├── backend/
│   ├── main.py              # FastAPI app, sync, conflicts, reports, CSV export
│   ├── database.py          # SQLite schema, migrations, CSV roster importers
│   ├── auth.py              # Registration, login, JWT auth, RBAC
│   ├── geofence.py          # GPS activation, Haversine distance, check-in
│   ├── faculty.csv          # Approved faculty list (email,name,department)
│   └── assemble.db          # Auto-created SQLite database
├── starter kit/
│   └── roster.csv           # Approved student list (enrollment_no,name,branch)
└── lib/
    ├── main.dart            # App entry, LocalStore, ApiService, SyncService, UI
    └── geofence_screens.dart# GPS session, check-in & live summary screens
```

---

## 🚀 Setup & Running

### 1. Backend Setup (FastAPI)

1. Navigate to the backend folder and install dependencies:
   ```bash
   pip install fastapi uvicorn pydantic python-jose[cryptography] email-validator
   ```

2. Prepare your CSV rosters:
   - **`roster.csv`** (columns: `enrollment_no,name,branch`)
   - **`faculty.csv`** (columns: `email,name,department`)

3. Set your secret key environment variable:
   - **PowerShell (Windows):**
     ```powershell
     $env:ASSEMBLE_SECRET_KEY = "your-strong-random-secret-key"
     $env:ASSEMBLE_ADMIN_KEY = "your-admin-key"
     ```
   - **macOS / Linux:**
     ```bash
     export ASSEMBLE_SECRET_KEY="your-strong-random-secret-key"
     export ASSEMBLE_ADMIN_KEY="your-admin-key"
     ```

4. Start the server on all network interfaces (so phones on the same Wi-Fi/hotspot can connect):
   ```bash
   uvicorn main:app --host 0.0.0.0 --port 8000 --reload
   ```

5. Verify the server is running:
   Open `http://localhost:8000/health` in your browser. It should return `{"status": "ok"}`.

---

### 2. Frontend Setup (Flutter)

1. Install packages and check for errors:
   ```bash
   flutter pub get
   flutter analyze
   ```

2. Run on a connected device or emulator:
   ```bash
   flutter run
   ```

3. **Connect to the Backend:**
   - Find your computer's local IPv4 address (`ipconfig` on Windows, `ifconfig`/`ip addr` on macOS/Linux).
   - On the app's **Login Screen**, tap the **Settings (gear icon)** in the top-right corner and enter:
     ```text
     http://<YOUR_IPV4_ADDRESS>:8000
     ```
   - *(If using the Android Emulator, use `http://10.0.2.2:8000`.)*

---

## 📦 Building a Standalone Android APK

To let students and faculty install the app without connecting to a laptop or emulator:

```bash
flutter build apk --release
```

The APK will be generated at:
```text
build/app/outputs/flutter-apk/app-release.apk
```

> **Note:** For 24/7 access outside a shared Wi-Fi/hotspot, deploy the FastAPI backend to a cloud host (e.g., Render or Railway) and update `defaultGeofenceBaseUrl` in `lib/geofence_screens.dart` before building the APK.

---

## 🔌 API Endpoints Overview

### Authentication
| Method | Endpoint | Description |
| :--- | :--- | :--- |
| `POST` | `/auth/register/student` | Self-register a student (verified against `students`) |
| `POST` | `/auth/register/faculty` | Self-register faculty (verified against `faculty_roster`) |
| `POST` | `/auth/login` | Log in with enrollment number or email; returns JWT |
| `POST` | `/auth/admin/approve-faculty/{account_id}` | Approve pending faculty (requires `x-admin-key`) |

### Core Attendance & Sync
| Method | Endpoint | Description |
| :--- | :--- | :--- |
| `GET` | `/health` | Server health check |
| `GET` | `/roster` | Fetch active student roster |
| `POST` | `/sessions` | Create a new session |
| `POST` | `/sync` | Upload batch of offline marks (`present`, `late`, `absent`) |
| `GET` | `/sessions/{session_id}/conflicts` | List conflicts for a session |
| `POST` | `/sessions/{session_id}/conflicts/{enrollment_no}/resolve` | Resolve a conflict |
| `GET` | `/sessions/{session_id}/attendance` | Final attendance list for a session |
| `GET` | `/sessions/{session_id}/export.csv` | Export session attendance as CSV |
| `GET` | `/students/me/attendance` | Authenticated student's attendance & stats |

### GPS Geofenced Attendance
| Method | Endpoint | Description |
| :--- | :--- | :--- |
| `POST` | `/sessions/{session_id}/activate` | Start a live GPS session & generate 6-digit code |
| `POST` | `/sessions/{session_id}/close` | Close an active GPS session |
| `GET` | `/sessions/active` | List currently active GPS sessions |
| `GET` | `/sessions/{session_id}/status` | Check public status of a session |
| `GET` | `/sessions/{session_id}/summary` | Faculty view of checked-in students |
| `POST` | `/sessions/{session_id}/check-in` | Student GPS check-in |

---

## 🧪 Testing & Verification

Run the included backend test script (including Change Request 01: Late):

```bash
python3 tricky_uploads.py --base-url http://localhost:8000 --roster roster.csv --late
```

### Offline-to-Online Manual Checklist
1. Log in as Faculty and tap **Download / Update Roster** while online.
2. Disable Wi-Fi / mobile data on the device.
3. Open an offline session and mark students as **PRESENT**, **LATE**, and **ABSENT**.
4. Force-close and reopen the app — confirm the pending marks remain queued.
5. Reconnect to the internet and tap **SYNC** — confirm the server accepts all marks and clears the queue.

---

## 📄 License

Developed for the **ASSEMBLE** project.