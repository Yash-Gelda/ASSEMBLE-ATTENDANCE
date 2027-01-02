import 'dart:convert';

import 'package:material_ui/material_ui.dart';
import 'package:http/http.dart' as http;
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite/sqflite.dart';
import 'package:uuid/uuid.dart';

import 'geofence_screens.dart';

// ------------------------------------------------------------
// APP ENTRY POINT
// ------------------------------------------------------------

void main() async {
  WidgetsFlutterBinding.ensureInitialized();
  await LocalStore.instance.init();
  runApp(const AssembleApp());
}

class AssembleApp extends StatelessWidget {
  const AssembleApp({super.key});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'ASSEMBLE',
      debugShowCheckedModeBanner: false,
      theme: ThemeData(
        useMaterial3: true,
        colorScheme: ColorScheme.fromSeed(seedColor: const Color(0xFF2457C5)),
      ),
      home: const LoginScreen(),
    );
  }
}

// ------------------------------------------------------------
// LOCAL DATABASE
// ------------------------------------------------------------

class LocalStore {
  LocalStore._();
  static final LocalStore instance = LocalStore._();

  Database? _db;
  Database get db => _db!;

  Future<void> init() async {
    final folder = await getDatabasesPath();
    final path = p.join(folder, 'assemble.db');

    _db = await openDatabase(
      path,
      version: 1,
      onCreate: (database, version) async {
        await database.execute('''
          CREATE TABLE students(
            enrollment_no TEXT PRIMARY KEY,
            name TEXT NOT NULL,
            branch TEXT
          )
        ''');

        await database.execute('''
          CREATE TABLE sessions(
            session_id TEXT PRIMARY KEY,
            course_code TEXT NOT NULL,
            created_at TEXT NOT NULL
          )
        ''');

        await database.execute('''
          CREATE TABLE marks(
            device_id TEXT NOT NULL,
            seq INTEGER NOT NULL,
            session_id TEXT NOT NULL,
            enrollment_no TEXT NOT NULL,
            status TEXT NOT NULL,
            marked_at TEXT NOT NULL,
            marked_by TEXT NOT NULL,
            synced INTEGER NOT NULL DEFAULT 0,
            PRIMARY KEY(device_id, seq)
          )
        ''');
      },
    );
  }

  Future<void> saveRoster(List<dynamic> students) async {
    final batch = db.batch();
    for (final item in students) {
      final student = Map<String, dynamic>.from(item);
      final enrollment = student['enrollment_no']?.toString() ?? '';
      if (enrollment.isEmpty) continue;

      batch.insert('students', {
        'enrollment_no': enrollment,
        'name': student['name']?.toString() ?? 'Unknown',
        'branch': student['branch']?.toString() ?? '',
      }, conflictAlgorithm: ConflictAlgorithm.replace);
    }
    await batch.commit(noResult: true);
  }

  Future<List<Map<String, dynamic>>> getStudents() {
    return db.query('students', orderBy: 'name COLLATE NOCASE');
  }

  Future<void> createSession(String id, String course) async {
    await db.insert('sessions', {
      'session_id': id,
      'course_code': course,
      'created_at': DateTime.now().toUtc().toIso8601String(),
    }, conflictAlgorithm: ConflictAlgorithm.ignore);
  }

  Future<List<Map<String, dynamic>>> getSessions() {
    return db.query('sessions', orderBy: 'created_at DESC');
  }

  Future<void> addMark({
    required String deviceId,
    required int seq,
    required String sessionId,
    required String enrollment,
    required String status,
  }) async {
    await db.insert('marks', {
      'device_id': deviceId,
      'seq': seq,
      'session_id': sessionId,
      'enrollment_no': enrollment,
      'status': status,
      'marked_at': DateTime.now().toUtc().toIso8601String(),
      'marked_by': 'faculty',
      'synced': 0,
    });
  }

  Future<List<Map<String, dynamic>>> pendingMarks() {
    return db.query('marks', where: 'synced = 0', orderBy: 'seq ASC');
  }

  Future<List<Map<String, dynamic>>> marksForSession(String sessionId) {
    return db.query(
      'marks',
      where: 'session_id = ?',
      whereArgs: [sessionId],
      orderBy: 'seq DESC',
    );
  }

  Future<void> markSynced(String deviceId, int seq) async {
    await db.update(
      'marks',
      {'synced': 1},
      where: 'device_id = ? AND seq = ?',
      whereArgs: [deviceId, seq],
    );
  }

  Future<int> pendingCount() async {
    final result = await db.rawQuery(
      'SELECT COUNT(*) AS total FROM marks WHERE synced = 0',
    );
    return Sqflite.firstIntValue(result) ?? 0;
  }

  Future<String> getDeviceId() async {
    final prefs = await SharedPreferences.getInstance();
    var id = prefs.getString('assemble_device_id');
    if (id == null) {
      id = const Uuid().v4();
      await prefs.setString('assemble_device_id', id);
    }
    return id;
  }

  Future<int> nextSequence() async {
    final prefs = await SharedPreferences.getInstance();
    final next = (prefs.getInt('assemble_next_seq') ?? 1);
    await prefs.setInt('assemble_next_seq', next + 1);
    return next;
  }

  Future<String> getBaseUrl() async {
    final prefs = await SharedPreferences.getInstance();
    return prefs.getString('assemble_server_url') ?? defaultGeofenceBaseUrl;
  }

  Future<void> saveBaseUrl(String url) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString('assemble_server_url', url);
  }

  Future<void> saveAuthData({
    required String token,
    required String role,
    required String name,
    String? enrollmentNo,
    String? email,
  }) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString('assemble_token', token);
    await prefs.setString('assemble_role', role);
    await prefs.setString('assemble_name', name);
    if (enrollmentNo != null) {
      await prefs.setString('assemble_enrollment_no', enrollmentNo);
    }
    if (email != null) {
      await prefs.setString('assemble_email', email);
    }
  }

  Future<String?> getAuthToken() async {
    final prefs = await SharedPreferences.getInstance();
    return prefs.getString('assemble_token');
  }

  Future<String?> getEnrollmentNo() async {
    final prefs = await SharedPreferences.getInstance();
    return prefs.getString('assemble_enrollment_no');
  }

  Future<String?> getUserName() async {
    final prefs = await SharedPreferences.getInstance();
    return prefs.getString('assemble_name');
  }

  Future<void> clearAuthData() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.remove('assemble_token');
    await prefs.remove('assemble_role');
    await prefs.remove('assemble_name');
    await prefs.remove('assemble_enrollment_no');
    await prefs.remove('assemble_email');
  }
}

// ------------------------------------------------------------
// BACKEND API SERVICE
// ------------------------------------------------------------

class ApiService {
  static final ApiService instance = ApiService._();
  ApiService._();

  Future<String> get baseUrl => LocalStore.instance.getBaseUrl();

  Future<Map<String, String>> getHeaders() async {
    final token = await LocalStore.instance.getAuthToken();
    return {
      'Content-Type': 'application/json',
      if (token != null) 'Authorization': 'Bearer $token',
    };
  }

  Future<dynamic> get(String endpoint) async {
    final url = await baseUrl;
    final response = await http
        .get(Uri.parse('$url$endpoint'), headers: await getHeaders())
        .timeout(const Duration(seconds: 15));

    if (response.statusCode < 200 || response.statusCode >= 300) {
      throw Exception(_extractError(response.body, response.statusCode));
    }
    return jsonDecode(response.body);
  }

  Future<dynamic> post(String endpoint, Map<String, dynamic> body) async {
    final url = await baseUrl;
    final response = await http
        .post(
          Uri.parse('$url$endpoint'),
          headers: await getHeaders(),
          body: jsonEncode(body),
        )
        .timeout(const Duration(seconds: 20));

    if (response.statusCode < 200 || response.statusCode >= 300) {
      throw Exception(_extractError(response.body, response.statusCode));
    }
    return jsonDecode(response.body);
  }

  String _extractError(String body, int statusCode) {
    try {
      final decoded = jsonDecode(body);
      if (decoded is Map && decoded['detail'] != null) {
        return decoded['detail'].toString();
      }
    } catch (_) {}
    return 'Server error $statusCode';
  }

  Future<dynamic> getMyAttendance() => get('/students/me/attendance');

  Future<dynamic> getActiveSessions() => get('/sessions/active');

  Future<void> downloadRoster() async {
    final result = await get('/roster');
    final List<dynamic> students = result is List
        ? result
        : (result is Map && result['students'] is List)
        ? result['students']
        : throw Exception('Unexpected roster response format');

    await LocalStore.instance.saveRoster(students);
  }

  Future<void> registerSession(String sessionId, String courseCode) async {
    await post('/sessions', {
      'session_id': sessionId,
      'course_code': courseCode,
    });
  }

  Future<Map<String, dynamic>> uploadMarks(
    String deviceId,
    String sessionId,
    List<Map<String, dynamic>> marks,
  ) async {
    final payload = marks.map((mark) {
      return {
        'seq': mark['seq'],
        'enrollment_no': mark['enrollment_no'],
        'status': mark['status'],
        'marked_at': mark['marked_at'],
        'marked_by': mark['marked_by'],
      };
    }).toList();

    final result = await post('/sync', {
      'device_id': deviceId,
      'session_id': sessionId,
      'marks': payload,
    });
    return Map<String, dynamic>.from(result);
  }

  Future<dynamic> getConflicts(String sessionId) =>
      get('/sessions/${Uri.encodeComponent(sessionId)}/conflicts');

  Future<dynamic> resolveConflict(
    String sessionId,
    String enrollment,
    String status,
  ) {
    return post(
      '/sessions/${Uri.encodeComponent(sessionId)}/conflicts/'
      '${Uri.encodeComponent(enrollment)}/resolve',
      {'status': status, 'resolved_by': 'faculty'},
    );
  }

  Future<Map<String, dynamic>> login(String identifier, String password) async {
    final result = await post('/auth/login', {
      'identifier': identifier,
      'password': password,
    });

    final data = Map<String, dynamic>.from(result);
    await LocalStore.instance.saveAuthData(
      token: data['access_token'],
      role: data['role'],
      name: data['name'],
      enrollmentNo: data['enrollment_no']?.toString(),
      email: data['email']?.toString(),
    );
    return data;
  }

  Future<Map<String, dynamic>> registerStudent({
    required String name,
    required String enrollmentNo,
    required String password,
  }) async {
    final result = await post('/auth/register/student', {
      'name': name,
      'enrollment_no': enrollmentNo,
      'password': password,
    });
    return Map<String, dynamic>.from(result);
  }

  Future<Map<String, dynamic>> registerFaculty({
    required String name,
    required String email,
    required String password,
  }) async {
    final result = await post('/auth/register/faculty', {
      'name': name,
      'email': email,
      'password': password,
    });
    return Map<String, dynamic>.from(result);
  }
}

// ------------------------------------------------------------
// SYNC SERVICE
// ------------------------------------------------------------

class SyncService {
  static Future<void> syncSession(String sessionId) async {
    final store = LocalStore.instance;
    final api = ApiService.instance;

    final sessions = await store.getSessions();
    final session = sessions.firstWhere((s) => s['session_id'] == sessionId);

    await api.registerSession(sessionId, session['course_code'].toString());

    final deviceId = await store.getDeviceId();
    final pending = await store.marksForSession(sessionId);
    final unsent = pending.where((m) => m['synced'] == 0).toList();

    if (unsent.isEmpty) return;

    final result = await api.uploadMarks(deviceId, sessionId, unsent);

    final accepted = (result['accepted'] as List? ?? [])
        .map((v) => (v as num).toInt())
        .toSet();
    final duplicates = (result['duplicates'] as List? ?? [])
        .map((v) => (v as num).toInt())
        .toSet();

    for (final mark in unsent) {
      final seq = (mark['seq'] as num).toInt();
      if (accepted.contains(seq) || duplicates.contains(seq)) {
        await store.markSynced(deviceId, seq);
      }
    }

    final rejected = result['rejected'] as List? ?? [];
    if (rejected.isNotEmpty) {
      throw Exception('${rejected.length} mark(s) were rejected.');
    }
  }

  static Future<void> syncAll() async {
    final sessions = await LocalStore.instance.getSessions();
    for (final session in sessions) {
      await syncSession(session['session_id'].toString());
    }
  }
}

// ------------------------------------------------------------
// COMMON UI HELPERS
// ------------------------------------------------------------

void showMessage(BuildContext context, String message) {
  ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(message)));
}

Widget sectionTitle(String title) {
  return Padding(
    padding: const EdgeInsets.only(bottom: 10),
    child: Text(
      title,
      style: const TextStyle(fontSize: 20, fontWeight: FontWeight.bold),
    ),
  );
}

// ------------------------------------------------------------
// LOGIN SCREEN (Student Enrollment No / Faculty Email)
// ------------------------------------------------------------

class LoginScreen extends StatefulWidget {
  const LoginScreen({super.key});

  @override
  State<LoginScreen> createState() => _LoginScreenState();
}

class _LoginScreenState extends State<LoginScreen> {
  final identifierController = TextEditingController();
  final passwordController = TextEditingController();

  bool isFaculty = false;
  bool loading = false;
  String? errorMessage;

  Future<void> configureServer() async {
    final controller = TextEditingController(
      text: await LocalStore.instance.getBaseUrl(),
    );
    if (!mounted) {
      controller.dispose();
      return;
    }

    await showDialog(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('Backend Server URL'),
        content: TextField(
          controller: controller,
          decoration: const InputDecoration(
            hintText: 'http://192.168.1.10:8000',
            labelText: 'Server address',
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () async {
              var url = controller.text.trim();
              while (url.endsWith('/')) {
                url = url.substring(0, url.length - 1);
              }
              await LocalStore.instance.saveBaseUrl(url);
              if (dialogContext.mounted) Navigator.pop(dialogContext);
              if (mounted) showMessage(context, 'Server URL saved.');
            },
            child: const Text('Save'),
          ),
        ],
      ),
    );
    controller.dispose();
  }

  Future<void> handleLogin() async {
    final identifier = identifierController.text.trim();
    final password = passwordController.text;

    if (identifier.isEmpty || password.isEmpty) {
      setState(() => errorMessage = 'Please enter your credentials.');
      return;
    }

    setState(() {
      loading = true;
      errorMessage = null;
    });

    try {
      final result = await ApiService.instance.login(identifier, password);
      if (!mounted) return;

      final role = result['role'];
      if (role == 'faculty') {
        Navigator.pushReplacement(
          context,
          MaterialPageRoute(builder: (_) => const FacultyDashboardScreen()),
        );
      } else if (role == 'student') {
        Navigator.pushReplacement(
          context,
          MaterialPageRoute(builder: (_) => const StudentDashboardScreen()),
        );
      } else {
        throw Exception('Unknown account role');
      }
    } catch (e) {
      if (!mounted) return;
      setState(() {
        errorMessage = e.toString().replaceFirst('Exception: ', '');
      });
    } finally {
      if (mounted) setState(() => loading = false);
    }
  }

  @override
  void dispose() {
    identifierController.dispose();
    passwordController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: const Text('ASSEMBLE'),
        centerTitle: true,
        actions: [
          IconButton(
            tooltip: 'Server Settings',
            icon: const Icon(Icons.settings),
            onPressed: configureServer,
          ),
        ],
      ),
      body: Center(
        child: SingleChildScrollView(
          padding: const EdgeInsets.all(24),
          child: Column(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              const Icon(Icons.school, size: 76, color: Color(0xFF2457C5)),
              const SizedBox(height: 16),
              const Text(
                'Welcome to ASSEMBLE',
                style: TextStyle(fontSize: 25, fontWeight: FontWeight.bold),
              ),
              const SizedBox(height: 24),
              SegmentedButton<bool>(
                segments: const [
                  ButtonSegment<bool>(
                    value: false,
                    label: Text('Student'),
                    icon: Icon(Icons.person),
                  ),
                  ButtonSegment<bool>(
                    value: true,
                    label: Text('Faculty'),
                    icon: Icon(Icons.school),
                  ),
                ],
                selected: {isFaculty},
                onSelectionChanged: (selection) {
                  setState(() {
                    isFaculty = selection.first;
                    identifierController.clear();
                    errorMessage = null;
                  });
                },
              ),
              const SizedBox(height: 24),
              TextField(
                controller: identifierController,
                keyboardType: isFaculty
                    ? TextInputType.emailAddress
                    : TextInputType.text,
                decoration: InputDecoration(
                  labelText: isFaculty
                      ? 'Faculty Email'
                      : 'Student Enrollment Number',
                  hintText: isFaculty
                      ? 'faculty@college.edu'
                      : 'e.g. 2024CS001',
                  prefixIcon: Icon(isFaculty ? Icons.email : Icons.badge),
                  border: const OutlineInputBorder(),
                ),
              ),
              const SizedBox(height: 16),
              TextField(
                controller: passwordController,
                obscureText: true,
                decoration: const InputDecoration(
                  labelText: 'Password',
                  prefixIcon: Icon(Icons.lock),
                  border: OutlineInputBorder(),
                ),
              ),
              const SizedBox(height: 20),
              if (errorMessage != null) ...[
                Text(errorMessage!, style: const TextStyle(color: Colors.red)),
                const SizedBox(height: 12),
              ],
              SizedBox(
                width: double.infinity,
                height: 48,
                child: FilledButton(
                  onPressed: loading ? null : handleLogin,
                  child: loading
                      ? const CircularProgressIndicator(color: Colors.white)
                      : Text(isFaculty ? 'FACULTY LOGIN' : 'STUDENT LOGIN'),
                ),
              ),
              if (!isFaculty) ...[
                const SizedBox(height: 12),
                TextButton(
                  onPressed: () {
                    Navigator.push(
                      context,
                      MaterialPageRoute(
                        builder: (_) => const StudentRegisterScreen(),
                      ),
                    );
                  },
                  child: const Text(
                    'New student? Create account / Set password',
                  ),
                ),
              ],
              if (isFaculty) ...[
                const SizedBox(height: 12),
                TextButton(
                  onPressed: () {
                    Navigator.push(
                      context,
                      MaterialPageRoute(
                        builder: (_) => const FacultyRegisterScreen(),
                      ),
                    );
                  },
                  child: const Text('New faculty? Create an account'),
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }
}

// ------------------------------------------------------------
// FACULTY DASHBOARD (GPS Attendance + Offline Attendance)
// ------------------------------------------------------------

class FacultyDashboardScreen extends StatefulWidget {
  const FacultyDashboardScreen({super.key});

  @override
  State<FacultyDashboardScreen> createState() => _FacultyDashboardScreenState();
}

class _FacultyDashboardScreenState extends State<FacultyDashboardScreen> {
  int pendingMarks = 0;
  String facultyName = 'Faculty';

  @override
  void initState() {
    super.initState();
    _loadInfo();
  }

  Future<void> _loadInfo() async {
    final count = await LocalStore.instance.pendingCount();
    final name = await LocalStore.instance.getUserName();
    if (mounted) {
      setState(() {
        pendingMarks = count;
        facultyName = name ?? 'Faculty';
      });
    }
  }

  Future<void> _logout() async {
    await LocalStore.instance.clearAuthData();
    if (!mounted) return;
    Navigator.pushAndRemoveUntil(
      context,
      MaterialPageRoute(builder: (_) => const LoginScreen()),
      (route) => false,
    );
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: const Text('Faculty Dashboard'),
        actions: [
          IconButton(
            icon: const Icon(Icons.logout),
            tooltip: 'Logout',
            onPressed: _logout,
          ),
        ],
      ),
      body: RefreshIndicator(
        onRefresh: _loadInfo,
        child: ListView(
          padding: const EdgeInsets.all(20),
          children: [
            Text(
              'Hello, $facultyName',
              style: const TextStyle(fontSize: 24, fontWeight: FontWeight.bold),
            ),
            const SizedBox(height: 6),
            const Text(
              'Choose how you want to take attendance.',
              style: TextStyle(color: Colors.blueGrey),
            ),
            const SizedBox(height: 24),

            // OPTION 1: GPS ATTENDANCE
            Card(
              color: const Color(0xFFFFF3D9),
              child: ListTile(
                contentPadding: const EdgeInsets.all(18),
                leading: const CircleAvatar(
                  radius: 28,
                  backgroundColor: Color(0xFFFFE0A3),
                  child: Icon(
                    Icons.location_on,
                    color: Color(0xFF9A5B00),
                    size: 32,
                  ),
                ),
                title: const Text(
                  'GPS Attendance',
                  style: TextStyle(fontWeight: FontWeight.bold, fontSize: 18),
                ),
                subtitle: const Padding(
                  padding: EdgeInsets.only(top: 6),
                  child: Text(
                    'Start a live GPS session with Session ID & 6-digit code for students to mark attendance.',
                  ),
                ),
                trailing: const Icon(Icons.arrow_forward_ios),
                onTap: () {
                  Navigator.push(
                    context,
                    MaterialPageRoute(
                      builder: (_) => const FacultyGeofenceScreen(),
                    ),
                  );
                },
              ),
            ),

            const SizedBox(height: 16),

            // OPTION 2: OFFLINE ATTENDANCE
            Card(
              color: const Color(0xFFE8F0FE),
              child: ListTile(
                contentPadding: const EdgeInsets.all(18),
                leading: const CircleAvatar(
                  radius: 28,
                  backgroundColor: Color(0xFFD2E3FC),
                  child: Icon(
                    Icons.fact_check,
                    color: Color(0xFF2457C5),
                    size: 32,
                  ),
                ),
                title: const Text(
                  'Offline Attendance',
                  style: TextStyle(fontWeight: FontWeight.bold, fontSize: 18),
                ),
                subtitle: Padding(
                  padding: const EdgeInsets.only(top: 6),
                  child: Text(
                    'Mark students Present, Late or Absent offline ($pendingMarks pending sync).',
                  ),
                ),
                trailing: const Icon(Icons.arrow_forward_ios),
                onTap: () async {
                  await Navigator.push(
                    context,
                    MaterialPageRoute(
                      builder: (_) => const OfflineFacultyScreen(),
                    ),
                  );
                  _loadInfo();
                },
              ),
            ),

            const SizedBox(height: 16),

            // LIVE GPS CHECK-IN SUMMARY
            Card(
              child: ListTile(
                contentPadding: const EdgeInsets.all(16),
                leading: const Icon(
                  Icons.people,
                  color: Colors.green,
                  size: 30,
                ),
                title: const Text(
                  'GPS Check-in Summary',
                  style: TextStyle(fontWeight: FontWeight.bold),
                ),
                subtitle: const Text('View students who checked in via GPS'),
                trailing: const Icon(Icons.chevron_right),
                onTap: () {
                  Navigator.push(
                    context,
                    MaterialPageRoute(
                      builder: (_) => const FacultyAttendanceDashboard(),
                    ),
                  );
                },
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class StudentRegisterScreen extends StatefulWidget {
  const StudentRegisterScreen({super.key});

  @override
  State<StudentRegisterScreen> createState() => _StudentRegisterScreenState();
}

class _StudentRegisterScreenState extends State<StudentRegisterScreen> {
  final nameController = TextEditingController();
  final enrollmentController = TextEditingController();
  final passwordController = TextEditingController();
  final confirmController = TextEditingController();

  bool loading = false;
  String? errorMessage;

  Future<void> handleRegister() async {
    final name = nameController.text.trim();
    final enrollment = enrollmentController.text.trim();
    final password = passwordController.text;
    final confirm = confirmController.text;

    if (name.length < 2 || enrollment.isEmpty) {
      setState(
        () => errorMessage = 'Enter your full name and enrollment number.',
      );
      return;
    }
    if (password.length < 8) {
      setState(() => errorMessage = 'Password must be at least 8 characters.');
      return;
    }
    if (password != confirm) {
      setState(() => errorMessage = 'Passwords do not match.');
      return;
    }

    setState(() {
      loading = true;
      errorMessage = null;
    });

    try {
      await ApiService.instance.registerStudent(
        name: name,
        enrollmentNo: enrollment,
        password: password,
      );
      if (!mounted) return;
      showMessage(context, 'Account created! You can now log in.');
      Navigator.pop(context);
    } catch (e) {
      if (!mounted) return;
      setState(() {
        errorMessage = e.toString().replaceFirst('Exception: ', '');
      });
    } finally {
      if (mounted) setState(() => loading = false);
    }
  }

  @override
  void dispose() {
    nameController.dispose();
    enrollmentController.dispose();
    passwordController.dispose();
    confirmController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('Student Registration')),
      body: SingleChildScrollView(
        padding: const EdgeInsets.all(24),
        child: Column(
          children: [
            TextField(
              controller: nameController,
              decoration: const InputDecoration(
                labelText: 'Full Name',
                prefixIcon: Icon(Icons.person),
                border: OutlineInputBorder(),
              ),
            ),
            const SizedBox(height: 16),
            TextField(
              controller: enrollmentController,
              decoration: const InputDecoration(
                labelText: 'Enrollment Number',
                hintText: 'Must be in class roster',
                prefixIcon: Icon(Icons.badge),
                border: OutlineInputBorder(),
              ),
            ),
            const SizedBox(height: 16),
            TextField(
              controller: passwordController,
              obscureText: true,
              decoration: const InputDecoration(
                labelText: 'Create Password (min 8 chars)',
                prefixIcon: Icon(Icons.lock),
                border: OutlineInputBorder(),
              ),
            ),
            const SizedBox(height: 16),
            TextField(
              controller: confirmController,
              obscureText: true,
              decoration: const InputDecoration(
                labelText: 'Confirm Password',
                prefixIcon: Icon(Icons.lock_outline),
                border: OutlineInputBorder(),
              ),
            ),
            const SizedBox(height: 20),
            if (errorMessage != null) ...[
              Text(errorMessage!, style: const TextStyle(color: Colors.red)),
              const SizedBox(height: 12),
            ],
            SizedBox(
              width: double.infinity,
              height: 48,
              child: FilledButton(
                onPressed: loading ? null : handleRegister,
                child: loading
                    ? const CircularProgressIndicator(color: Colors.white)
                    : const Text('CREATE ACCOUNT'),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

// ------------------------------------------------------------
// OFFLINE ATTENDANCE MANAGEMENT SCREEN (FACULTY)
// ------------------------------------------------------------

class OfflineFacultyScreen extends StatefulWidget {
  const OfflineFacultyScreen({super.key});

  @override
  State<OfflineFacultyScreen> createState() => _OfflineFacultyScreenState();
}

class _OfflineFacultyScreenState extends State<OfflineFacultyScreen> {
  final courseController = TextEditingController();
  bool loading = false;
  List<Map<String, dynamic>> sessions = [];

  @override
  void initState() {
    super.initState();
    loadSessions();
  }

  @override
  void dispose() {
    courseController.dispose();
    super.dispose();
  }

  Future<void> loadSessions() async {
    final data = await LocalStore.instance.getSessions();
    if (mounted) setState(() => sessions = data);
  }

  Future<void> downloadRoster() async {
    setState(() => loading = true);
    try {
      await ApiService.instance.downloadRoster();
      final students = await LocalStore.instance.getStudents();
      if (mounted) {
        showMessage(context, 'Roster downloaded: ${students.length} students.');
      }
    } catch (e) {
      if (mounted) showMessage(context, 'Roster download failed: $e');
    } finally {
      if (mounted) setState(() => loading = false);
    }
  }

  Future<void> createSession() async {
    final course = courseController.text.trim();
    if (course.isEmpty) {
      showMessage(context, 'Enter a course code.');
      return;
    }

    final id = const Uuid().v4();
    await LocalStore.instance.createSession(id, course);
    courseController.clear();
    await loadSessions();

    if (mounted) {
      showMessage(context, 'Session created locally for offline attendance.');
    }
  }

  Future<void> openSession(Map<String, dynamic> session) async {
    await Navigator.push(
      context,
      MaterialPageRoute(
        builder: (_) => AttendanceScreen(
          sessionId: session['session_id'].toString(),
          courseCode: session['course_code'].toString(),
        ),
      ),
    );
    loadSessions();
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: const Text('Offline Attendance'),
        actions: [
          IconButton(
            tooltip: 'Pending Sync Queue',
            icon: const Icon(Icons.cloud_upload_outlined),
            onPressed: () {
              Navigator.push(
                context,
                MaterialPageRoute(builder: (_) => const QueueScreen()),
              );
            },
          ),
        ],
      ),
      body: ListView(
        padding: const EdgeInsets.all(18),
        children: [
          sectionTitle('Class Roster'),
          ElevatedButton.icon(
            onPressed: loading ? null : downloadRoster,
            icon: const Icon(Icons.download),
            label: Text(
              loading ? 'Downloading...' : 'DOWNLOAD / UPDATE ROSTER',
            ),
          ),
          const SizedBox(height: 24),
          sectionTitle('Create Offline Session'),
          TextField(
            controller: courseController,
            decoration: const InputDecoration(
              border: OutlineInputBorder(),
              labelText: 'Course code',
              hintText: 'e.g. CS101',
            ),
          ),
          const SizedBox(height: 12),
          FilledButton.icon(
            onPressed: createSession,
            icon: const Icon(Icons.add),
            label: const Text('CREATE SESSION'),
          ),
          const SizedBox(height: 24),
          sectionTitle('Your Sessions'),
          if (sessions.isEmpty)
            const Text('No sessions created yet.')
          else
            ...sessions.map(
              (session) => Card(
                child: ListTile(
                  title: Text(session['course_code'].toString()),
                  subtitle: Text(
                    session['session_id'].toString(),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                  trailing: const Icon(Icons.arrow_forward_ios, size: 16),
                  onTap: () => openSession(session),
                ),
              ),
            ),
        ],
      ),
    );
  }
}

// ------------------------------------------------------------
// OFFLINE MARKING SCREEN (Filter Chips + Sync Banner)
// ------------------------------------------------------------

class AttendanceScreen extends StatefulWidget {
  final String sessionId;
  final String courseCode;

  const AttendanceScreen({
    super.key,
    required this.sessionId,
    required this.courseCode,
  });

  @override
  State<AttendanceScreen> createState() => _AttendanceScreenState();
}

class _AttendanceScreenState extends State<AttendanceScreen> {
  final searchController = TextEditingController();
  List<Map<String, dynamic>> students = [];
  List<Map<String, dynamic>> marks = [];
  bool loading = true;
  String activeFilter = 'all';

  @override
  void initState() {
    super.initState();
    loadData();
  }

  @override
  void dispose() {
    searchController.dispose();
    super.dispose();
  }

  Future<void> loadData() async {
    final roster = await LocalStore.instance.getStudents();
    final saved = await LocalStore.instance.marksForSession(widget.sessionId);
    if (!mounted) return;
    setState(() {
      students = roster;
      marks = saved;
      loading = false;
    });
  }

  String? statusFor(String enrollment) {
    final matching = marks
        .where((m) => m['enrollment_no'] == enrollment)
        .toList();
    if (matching.isEmpty) return null;
    matching.sort((a, b) => (b['seq'] as int).compareTo(a['seq'] as int));
    return matching.first['status']?.toString();
  }

  Future<void> markStudent(String enrollment, String status) async {
    final deviceId = await LocalStore.instance.getDeviceId();
    final seq = await LocalStore.instance.nextSequence();

    await LocalStore.instance.addMark(
      deviceId: deviceId,
      seq: seq,
      sessionId: widget.sessionId,
      enrollment: enrollment,
      status: status,
    );
    await loadData();
  }

  Future<void> syncThisSession() async {
    try {
      await SyncService.syncSession(widget.sessionId);
      await loadData();
      if (mounted) showMessage(context, 'Session sync completed.');
    } catch (e) {
      if (mounted) showMessage(context, 'Sync failed: $e');
    }
  }

  @override
  Widget build(BuildContext context) {
    final query = searchController.text.toLowerCase();
    final filtered = students.where((student) {
      final name = student['name'].toString().toLowerCase();
      final enrollment = student['enrollment_no'].toString().toLowerCase();
      final matchesSearch = name.contains(query) || enrollment.contains(query);
      if (!matchesSearch) return false;

      final s = statusFor(student['enrollment_no'].toString());
      if (activeFilter == 'all') return true;
      if (activeFilter == 'unmarked') return s == null;
      return s == activeFilter;
    }).toList();

    final pending = marks.where((m) => m['synced'] == 0).length;

    return Scaffold(
      appBar: AppBar(title: Text('${widget.courseCode} - Offline')),
      body: loading
          ? const Center(child: CircularProgressIndicator())
          : Column(
              children: [
                Padding(
                  padding: const EdgeInsets.all(14),
                  child: Column(
                    children: [
                      TextField(
                        controller: searchController,
                        decoration: const InputDecoration(
                          prefixIcon: Icon(Icons.search),
                          hintText: 'Search name or enrollment number',
                          border: OutlineInputBorder(),
                        ),
                        onChanged: (_) => setState(() {}),
                      ),
                      const SizedBox(height: 10),
                      Row(
                        children: [
                          Expanded(child: Text('${students.length} students')),
                          Text(
                            '$pending pending',
                            style: const TextStyle(
                              color: Colors.orange,
                              fontWeight: FontWeight.bold,
                            ),
                          ),
                        ],
                      ),
                      const SizedBox(height: 10),
                      SingleChildScrollView(
                        scrollDirection: Axis.horizontal,
                        child: Row(
                          children:
                              ['all', 'present', 'late', 'absent', 'unmarked']
                                  .map(
                                    (filter) => Padding(
                                      padding: const EdgeInsets.only(right: 6),
                                      child: ChoiceChip(
                                        label: Text(filter.toUpperCase()),
                                        selected: activeFilter == filter,
                                        onSelected: (_) => setState(
                                          () => activeFilter = filter,
                                        ),
                                      ),
                                    ),
                                  )
                                  .toList(),
                        ),
                      ),
                      if (pending > 0) ...[
                        const SizedBox(height: 8),
                        Container(
                          width: double.infinity,
                          padding: const EdgeInsets.symmetric(
                            horizontal: 12,
                            vertical: 8,
                          ),
                          decoration: BoxDecoration(
                            color: Colors.orange.shade50,
                            borderRadius: BorderRadius.circular(8),
                            border: Border.all(color: Colors.orange.shade200),
                          ),
                          child: Row(
                            children: [
                              const Icon(
                                Icons.cloud_off,
                                color: Colors.orange,
                                size: 18,
                              ),
                              const SizedBox(width: 8),
                              Expanded(
                                child: Text(
                                  '$pending mark(s) waiting to sync',
                                  style: TextStyle(
                                    color: Colors.orange.shade900,
                                    fontWeight: FontWeight.w600,
                                  ),
                                ),
                              ),
                              TextButton(
                                onPressed: syncThisSession,
                                child: const Text('SYNC NOW'),
                              ),
                            ],
                          ),
                        ),
                      ],
                    ],
                  ),
                ),
                Expanded(
                  child: filtered.isEmpty
                      ? const Center(
                          child: Text('No students match this filter.'),
                        )
                      : ListView.builder(
                          itemCount: filtered.length,
                          itemBuilder: (context, index) {
                            final student = filtered[index];
                            final enrollment = student['enrollment_no']
                                .toString();
                            final status = statusFor(enrollment);

                            return Card(
                              margin: const EdgeInsets.symmetric(
                                horizontal: 12,
                                vertical: 4,
                              ),
                              child: Padding(
                                padding: const EdgeInsets.all(10),
                                child: Column(
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  children: [
                                    Text(
                                      student['name'].toString(),
                                      style: const TextStyle(
                                        fontWeight: FontWeight.bold,
                                        fontSize: 16,
                                      ),
                                    ),
                                    Text(
                                      '$enrollment • ${student['branch']}',
                                      style: const TextStyle(
                                        color: Colors.blueGrey,
                                        fontSize: 12,
                                      ),
                                    ),
                                    const SizedBox(height: 8),
                                    Wrap(
                                      spacing: 6,
                                      runSpacing: 6,
                                      crossAxisAlignment:
                                          WrapCrossAlignment.center,
                                      alignment: WrapAlignment.spaceBetween,
                                      children: [
                                        if (status != null)
                                          Chip(
                                            label: Text(
                                              status.toUpperCase(),
                                              style: TextStyle(
                                                fontWeight: FontWeight.bold,
                                                color: status == 'present'
                                                    ? Colors.green.shade800
                                                    : status == 'late'
                                                    ? Colors.orange.shade800
                                                    : Colors.red.shade800,
                                              ),
                                            ),
                                            backgroundColor: status == 'present'
                                                ? Colors.green.shade50
                                                : status == 'late'
                                                ? Colors.orange.shade50
                                                : Colors.red.shade50,
                                            visualDensity:
                                                VisualDensity.compact,
                                          ),
                                        Wrap(
                                          spacing: 6,
                                          children: [
                                            TextButton(
                                              onPressed: () => markStudent(
                                                enrollment,
                                                'absent',
                                              ),
                                              child: const Text('ABSENT'),
                                            ),
                                            OutlinedButton(
                                              onPressed: () => markStudent(
                                                enrollment,
                                                'late',
                                              ),
                                              child: const Text('LATE'),
                                            ),
                                            FilledButton(
                                              onPressed: () => markStudent(
                                                enrollment,
                                                'present',
                                              ),
                                              child: const Text('PRESENT'),
                                            ),
                                          ],
                                        ),
                                      ],
                                    ),
                                  ],
                                ),
                              ),
                            );
                          },
                        ),
                ),
                SafeArea(
                  top: false,
                  child: Padding(
                    padding: const EdgeInsets.all(12),
                    child: Row(
                      children: [
                        Expanded(
                          child: OutlinedButton.icon(
                            onPressed: () {
                              Navigator.push(
                                context,
                                MaterialPageRoute(
                                  builder: (_) => ConflictScreen(
                                    sessionId: widget.sessionId,
                                  ),
                                ),
                              );
                            },
                            icon: const Icon(Icons.warning_amber),
                            label: const Text('CONFLICTS'),
                          ),
                        ),
                        const SizedBox(width: 10),
                        Expanded(
                          child: FilledButton.icon(
                            onPressed: syncThisSession,
                            icon: const Icon(Icons.sync),
                            label: const Text('SYNC'),
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ],
            ),
    );
  }
}

// ------------------------------------------------------------
// PENDING QUEUE & CONFLICTS SCREENS
// ------------------------------------------------------------

class QueueScreen extends StatefulWidget {
  const QueueScreen({super.key});

  @override
  State<QueueScreen> createState() => _QueueScreenState();
}

class _QueueScreenState extends State<QueueScreen> {
  List<Map<String, dynamic>> pending = [];
  bool loading = true;

  @override
  void initState() {
    super.initState();
    load();
  }

  Future<void> load() async {
    final data = await LocalStore.instance.pendingMarks();
    if (mounted) {
      setState(() {
        pending = data;
        loading = false;
      });
    }
  }

  Future<void> syncAll() async {
    try {
      await SyncService.syncAll();
      await load();
      if (mounted) showMessage(context, 'Sync completed.');
    } catch (e) {
      if (mounted) showMessage(context, 'Sync failed: $e');
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('Pending Attendance Queue')),
      body: loading
          ? const Center(child: CircularProgressIndicator())
          : Column(
              children: [
                Padding(
                  padding: const EdgeInsets.all(16),
                  child: Text(
                    '${pending.length} mark(s) waiting to sync.',
                    style: const TextStyle(fontWeight: FontWeight.bold),
                  ),
                ),
                Expanded(
                  child: pending.isEmpty
                      ? const Center(child: Text('Queue is empty.'))
                      : ListView.builder(
                          itemCount: pending.length,
                          itemBuilder: (context, index) {
                            final mark = pending[index];
                            return ListTile(
                              leading: const Icon(
                                Icons.cloud_upload_outlined,
                                color: Colors.orange,
                              ),
                              title: Text(mark['enrollment_no'].toString()),
                              subtitle: Text(
                                '${mark['status']} • ${mark['session_id']}',
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                              ),
                              trailing: Text('Seq ${mark['seq']}'),
                            );
                          },
                        ),
                ),
                Padding(
                  padding: const EdgeInsets.all(16),
                  child: SizedBox(
                    width: double.infinity,
                    child: FilledButton.icon(
                      onPressed: syncAll,
                      icon: const Icon(Icons.sync),
                      label: const Text('SYNC ALL'),
                    ),
                  ),
                ),
              ],
            ),
    );
  }
}

class ConflictScreen extends StatefulWidget {
  final String sessionId;
  const ConflictScreen({super.key, required this.sessionId});

  @override
  State<ConflictScreen> createState() => _ConflictScreenState();
}

class _ConflictScreenState extends State<ConflictScreen> {
  List<dynamic> conflicts = [];
  bool loading = true;

  @override
  void initState() {
    super.initState();
    load();
  }

  Future<void> load() async {
    try {
      final result = await ApiService.instance.getConflicts(widget.sessionId);
      final list = result['conflicts'] as List? ?? [];
      if (mounted) {
        setState(() {
          conflicts = list;
          loading = false;
        });
      }
    } catch (e) {
      if (mounted) {
        setState(() => loading = false);
        showMessage(context, 'Could not load conflicts: $e');
      }
    }
  }

  Future<void> resolve(String enrollment, String status) async {
    try {
      await ApiService.instance.resolveConflict(
        widget.sessionId,
        enrollment,
        status,
      );
      await load();
      if (mounted) showMessage(context, 'Faculty decision saved.');
    } catch (e) {
      if (mounted) showMessage(context, 'Resolution failed: $e');
    }
  }

  @override
  Widget build(BuildContext context) {
    final open = conflicts.where((c) => c['resolved'] != true).toList();
    return Scaffold(
      appBar: AppBar(
        title: const Text('Attendance Conflicts'),
        actions: [IconButton(onPressed: load, icon: const Icon(Icons.refresh))],
      ),
      body: loading
          ? const Center(child: CircularProgressIndicator())
          : open.isEmpty
          ? const Center(child: Text('No open conflicts found.'))
          : ListView.builder(
              padding: const EdgeInsets.all(12),
              itemCount: open.length,
              itemBuilder: (context, index) {
                final conflict = open[index];
                final enrollment = conflict['enrollment_no'].toString();
                final claims = conflict['claims'] as List? ?? [];

                return Card(
                  child: Padding(
                    padding: const EdgeInsets.all(15),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          enrollment,
                          style: const TextStyle(
                            fontWeight: FontWeight.bold,
                            fontSize: 18,
                          ),
                        ),
                        const SizedBox(height: 8),
                        ...claims.map(
                          (c) => Text('${c['device_id']} → ${c['status']}'),
                        ),
                        const SizedBox(height: 12),
                        Row(
                          children: [
                            Expanded(
                              child: FilledButton(
                                onPressed: () => resolve(enrollment, 'present'),
                                child: const Text('PRESENT'),
                              ),
                            ),
                            const SizedBox(width: 8),
                            Expanded(
                              child: OutlinedButton(
                                onPressed: () => resolve(enrollment, 'late'),
                                child: const Text('LATE'),
                              ),
                            ),
                            const SizedBox(width: 8),
                            Expanded(
                              child: OutlinedButton(
                                onPressed: () => resolve(enrollment, 'absent'),
                                child: const Text('ABSENT'),
                              ),
                            ),
                          ],
                        ),
                      ],
                    ),
                  ),
                );
              },
            ),
    );
  }
}

// ------------------------------------------------------------
// STUDENT DASHBOARD (Progress Ring + Breakdown Pills)
// ------------------------------------------------------------

class StudentDashboardScreen extends StatefulWidget {
  const StudentDashboardScreen({super.key});

  @override
  State<StudentDashboardScreen> createState() => _StudentDashboardScreenState();
}

class _StudentDashboardScreenState extends State<StudentDashboardScreen> {
  bool loading = true;
  int attendedCount = 0;
  int totalSessions = 0;
  double attendancePercentage = 0.0;
  String studentName = 'Student';
  String? enrollmentNo;
  List<dynamic> attendanceHistory = [];
  List<dynamic> activeSessions = [];

  @override
  void initState() {
    super.initState();
    loadDashboard();
  }

  Future<void> loadDashboard() async {
    setState(() => loading = true);
    try {
      final savedEnrollment = await LocalStore.instance.getEnrollmentNo();
      final savedName = await LocalStore.instance.getUserName();

      final attendanceData = await ApiService.instance.getMyAttendance();
      final activeData = await ApiService.instance.getActiveSessions();

      if (!mounted) return;
      setState(() {
        enrollmentNo =
            attendanceData['student']?['enrollment_no']?.toString() ??
            savedEnrollment;
        studentName =
            attendanceData['student']?['name']?.toString() ??
            savedName ??
            'Student';
        attendedCount =
            (attendanceData['attended_count'] as num?)?.toInt() ?? 0;
        totalSessions =
            (attendanceData['total_sessions'] as num?)?.toInt() ?? 0;
        attendancePercentage =
            (attendanceData['attendance_percentage'] as num?)?.toDouble() ??
            0.0;
        attendanceHistory = attendanceData['attendance'] as List? ?? [];
        activeSessions = activeData['active_sessions'] as List? ?? [];
        loading = false;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() => loading = false);
      showMessage(context, 'Error loading dashboard: $e');
    }
  }

  Future<void> openMarkAttendance({String? sessionId}) async {
    await Navigator.push(
      context,
      MaterialPageRoute(
        builder: (_) => StudentCheckInScreen(
          initialSessionId: sessionId,
          initialEnrollmentNo: enrollmentNo,
        ),
      ),
    );
    loadDashboard();
  }

  Future<void> _logout() async {
    await LocalStore.instance.clearAuthData();
    if (!mounted) return;
    Navigator.pushAndRemoveUntil(
      context,
      MaterialPageRoute(builder: (_) => const LoginScreen()),
      (route) => false,
    );
  }

  @override
  Widget build(BuildContext context) {
    final presentCount = attendanceHistory
        .where((r) => r['status'] == 'present')
        .length;
    final lateCount = attendanceHistory
        .where((r) => r['status'] == 'late')
        .length;
    final absentCount = attendanceHistory
        .where((r) => r['status'] == 'absent')
        .length;
    final ringColor = attendancePercentage >= 75
        ? Colors.greenAccent
        : attendancePercentage >= 60
        ? Colors.orangeAccent
        : Colors.redAccent;

    return Scaffold(
      appBar: AppBar(
        title: const Text('Student Dashboard'),
        actions: [
          IconButton(icon: const Icon(Icons.refresh), onPressed: loadDashboard),
          IconButton(
            icon: const Icon(Icons.logout),
            tooltip: 'Logout',
            onPressed: _logout,
          ),
        ],
      ),
      body: RefreshIndicator(
        onRefresh: loadDashboard,
        child: ListView(
          padding: const EdgeInsets.all(20),
          children: [
            // TOP SUMMARY: PROGRESS RING & BREAKDOWN
            Card(
              color: const Color(0xFF2457C5),
              child: Padding(
                padding: const EdgeInsets.all(20),
                child: loading
                    ? const Center(
                        child: CircularProgressIndicator(color: Colors.white),
                      )
                    : Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            studentName,
                            style: const TextStyle(
                              color: Colors.white,
                              fontSize: 20,
                              fontWeight: FontWeight.bold,
                            ),
                          ),
                          if (enrollmentNo != null)
                            Text(
                              'Enrollment: $enrollmentNo',
                              style: const TextStyle(color: Colors.white70),
                            ),
                          const SizedBox(height: 18),
                          Row(
                            mainAxisAlignment: MainAxisAlignment.spaceAround,
                            children: [
                              SizedBox(
                                height: 78,
                                width: 78,
                                child: Stack(
                                  alignment: Alignment.center,
                                  children: [
                                    CircularProgressIndicator(
                                      value: (attendancePercentage / 100).clamp(
                                        0.0,
                                        1.0,
                                      ),
                                      strokeWidth: 7,
                                      backgroundColor: Colors.white24,
                                      valueColor: AlwaysStoppedAnimation<Color>(
                                        ringColor,
                                      ),
                                    ),
                                    Text(
                                      '${attendancePercentage.toStringAsFixed(0)}%',
                                      style: const TextStyle(
                                        color: Colors.white,
                                        fontWeight: FontWeight.bold,
                                        fontSize: 18,
                                      ),
                                    ),
                                  ],
                                ),
                              ),
                              Expanded(
                                child: Column(
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  children: [
                                    Text(
                                      '$attendedCount / $totalSessions Classes',
                                      style: const TextStyle(
                                        color: Colors.white,
                                        fontSize: 20,
                                        fontWeight: FontWeight.bold,
                                      ),
                                    ),
                                    const SizedBox(height: 8),
                                    Wrap(
                                      spacing: 6,
                                      runSpacing: 4,
                                      children: [
                                        Chip(
                                          visualDensity: VisualDensity.compact,
                                          label: Text('P: $presentCount'),
                                          backgroundColor:
                                              Colors.green.shade100,
                                        ),
                                        Chip(
                                          visualDensity: VisualDensity.compact,
                                          label: Text('L: $lateCount'),
                                          backgroundColor:
                                              Colors.orange.shade100,
                                        ),
                                        Chip(
                                          visualDensity: VisualDensity.compact,
                                          label: Text('A: $absentCount'),
                                          backgroundColor: Colors.red.shade100,
                                        ),
                                      ],
                                    ),
                                  ],
                                ),
                              ),
                            ],
                          ),
                        ],
                      ),
              ),
            ),

            const SizedBox(height: 20),

            // LIVE SESSIONS STARTED BY FACULTY
            if (activeSessions.isNotEmpty) ...[
              sectionTitle('Live Attendance Sessions'),
              ...activeSessions.map((session) {
                final sid = session['session_id'].toString();
                final course = session['course_code'].toString();
                return Card(
                  color: const Color(0xFFE8F5E9),
                  child: ListTile(
                    leading: const Icon(Icons.sensors, color: Colors.green),
                    title: Text(
                      course,
                      style: const TextStyle(fontWeight: FontWeight.bold),
                    ),
                    subtitle: Text('Session ID: $sid'),
                    trailing: FilledButton(
                      onPressed: () => openMarkAttendance(sessionId: sid),
                      child: const Text('MARK'),
                    ),
                  ),
                );
              }),
              const SizedBox(height: 16),
            ],

            // MANUAL / DIRECT MARK ATTENDANCE CARD
            Card(
              child: Padding(
                padding: const EdgeInsets.all(18),
                child: Column(
                  children: [
                    const Icon(
                      Icons.location_on,
                      size: 46,
                      color: Colors.green,
                    ),
                    const SizedBox(height: 8),
                    const Text(
                      'Mark Your Attendance',
                      style: TextStyle(
                        fontSize: 18,
                        fontWeight: FontWeight.bold,
                      ),
                    ),
                    const SizedBox(height: 6),
                    const Text(
                      'Enter Session ID, your Enrollment No, and the 6-digit code when faculty starts attendance.',
                      textAlign: TextAlign.center,
                      style: TextStyle(color: Colors.blueGrey),
                    ),
                    const SizedBox(height: 14),
                    SizedBox(
                      width: double.infinity,
                      child: FilledButton.icon(
                        onPressed: () => openMarkAttendance(),
                        icon: const Icon(Icons.check_circle),
                        label: const Text('MARK ATTENDANCE'),
                      ),
                    ),
                  ],
                ),
              ),
            ),

            const SizedBox(height: 24),
            sectionTitle('Attendance History'),
            if (attendanceHistory.isEmpty)
              const Text('No attendance records yet.')
            else
              ...attendanceHistory.map((record) {
                final status = record['status'].toString();
                return Card(
                  child: ListTile(
                    leading: Icon(
                      status == 'present'
                          ? Icons.check_circle
                          : status == 'late'
                          ? Icons.schedule
                          : status == 'absent'
                          ? Icons.cancel
                          : Icons.help,
                      color: status == 'present'
                          ? Colors.green
                          : status == 'late'
                          ? Colors.orange
                          : status == 'absent'
                          ? Colors.red
                          : Colors.grey,
                    ),
                    title: Text(record['session_id'].toString()),
                    trailing: Text(
                      status.toUpperCase(),
                      style: TextStyle(
                        fontWeight: FontWeight.bold,
                        color: status == 'present'
                            ? Colors.green.shade800
                            : status == 'late'
                            ? Colors.orange.shade800
                            : status == 'absent'
                            ? Colors.red.shade800
                            : Colors.grey.shade800,
                      ),
                    ),
                  ),
                );
              }),
          ],
        ),
      ),
    );
  }
}

class FacultyRegisterScreen extends StatefulWidget {
  const FacultyRegisterScreen({super.key});

  @override
  State<FacultyRegisterScreen> createState() => _FacultyRegisterScreenState();
}

class _FacultyRegisterScreenState extends State<FacultyRegisterScreen> {
  final nameController = TextEditingController();
  final emailController = TextEditingController();
  final passwordController = TextEditingController();
  final confirmController = TextEditingController();

  bool loading = false;
  String? errorMessage;

  Future<void> handleRegister() async {
    final name = nameController.text.trim();
    final email = emailController.text.trim();
    final password = passwordController.text;
    final confirm = confirmController.text;

    if (name.length < 2 || email.isEmpty) {
      setState(() => errorMessage = 'Enter your full name and faculty email.');
      return;
    }
    if (password.length < 8) {
      setState(() => errorMessage = 'Password must be at least 8 characters.');
      return;
    }
    if (password != confirm) {
      setState(() => errorMessage = 'Passwords do not match.');
      return;
    }

    setState(() {
      loading = true;
      errorMessage = null;
    });

    try {
      await ApiService.instance.registerFaculty(
        name: name,
        email: email,
        password: password,
      );
      if (!mounted) return;
      showMessage(context, 'Account created! You can now log in.');
      Navigator.pop(context);
    } catch (e) {
      if (!mounted) return;
      setState(() {
        errorMessage = e.toString().replaceFirst('Exception: ', '');
      });
    } finally {
      if (mounted) setState(() => loading = false);
    }
  }

  @override
  void dispose() {
    nameController.dispose();
    emailController.dispose();
    passwordController.dispose();
    confirmController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('Faculty Registration')),
      body: SingleChildScrollView(
        padding: const EdgeInsets.all(24),
        child: Column(
          children: [
            TextField(
              controller: nameController,
              decoration: const InputDecoration(
                labelText: 'Full Name',
                prefixIcon: Icon(Icons.person),
                border: OutlineInputBorder(),
              ),
            ),
            const SizedBox(height: 16),
            TextField(
              controller: emailController,
              keyboardType: TextInputType.emailAddress,
              decoration: const InputDecoration(
                labelText: 'Faculty Email',
                prefixIcon: Icon(Icons.email),
                border: OutlineInputBorder(),
              ),
            ),
            const SizedBox(height: 16),
            TextField(
              controller: passwordController,
              obscureText: true,
              decoration: const InputDecoration(
                labelText: 'Create Password (min 8 chars)',
                prefixIcon: Icon(Icons.lock),
                border: OutlineInputBorder(),
              ),
            ),
            const SizedBox(height: 16),
            TextField(
              controller: confirmController,
              obscureText: true,
              decoration: const InputDecoration(
                labelText: 'Confirm Password',
                prefixIcon: Icon(Icons.lock_outline),
                border: OutlineInputBorder(),
              ),
            ),
            const SizedBox(height: 20),
            if (errorMessage != null) ...[
              Text(errorMessage!, style: const TextStyle(color: Colors.red)),
              const SizedBox(height: 12),
            ],
            SizedBox(
              width: double.infinity,
              height: 48,
              child: FilledButton(
                onPressed: loading ? null : handleRegister,
                child: loading
                    ? const CircularProgressIndicator(color: Colors.white)
                    : const Text('CREATE ACCOUNT'),
              ),
            ),
          ],
        ),
      ),
    );
  }
}
