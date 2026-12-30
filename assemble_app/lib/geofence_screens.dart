import 'dart:async';
import 'dart:convert';

import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart';
import 'package:geolocator/geolocator.dart';
import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';

const String defaultGeofenceBaseUrl = 'http://10.175.44.246:8000';

class GeofenceApi {
  static Future<String> getBaseUrl() async {
    final prefs = await SharedPreferences.getInstance();
    return prefs.getString('assemble_server_url') ?? defaultGeofenceBaseUrl;
  }

  static Future<Map<String, String>> getHeaders({bool json = false}) async {
    final prefs = await SharedPreferences.getInstance();
    final token = prefs.getString('assemble_token');

    final headers = <String, String>{};
    if (json) {
      headers['Content-Type'] = 'application/json';
    }
    if (token != null && token.isNotEmpty) {
      headers['Authorization'] = 'Bearer $token';
    }
    return headers;
  }

  static Future<Map<String, dynamic>> post(
    String path,
    Map<String, dynamic> body,
  ) async {
    final baseUrl = await getBaseUrl();
    final response = await http
        .post(
          Uri.parse('$baseUrl$path'),
          headers: await getHeaders(json: true),
          body: jsonEncode(body),
        )
        .timeout(const Duration(seconds: 20));

    return _decodeResponse(response);
  }

  static Future<Map<String, dynamic>> get(String path) async {
    final baseUrl = await getBaseUrl();
    final response = await http
        .get(Uri.parse('$baseUrl$path'), headers: await getHeaders())
        .timeout(const Duration(seconds: 20));

    return _decodeResponse(response);
  }

  static Map<String, dynamic> _decodeResponse(http.Response response) {
    final isSuccessful =
        response.statusCode >= 200 && response.statusCode < 300;
    dynamic data;
    try {
      data = jsonDecode(response.body);
    } on FormatException {
      if (!isSuccessful) {
        throw Exception('Request failed (HTTP ${response.statusCode}).');
      }
      throw Exception('Server returned an invalid response.');
    }

    if (!isSuccessful) {
      final detail = data is Map ? data['detail']?.toString() : null;
      throw Exception(
        detail ?? 'Request failed (HTTP ${response.statusCode}).',
      );
    }

    if (data is! Map) {
      throw Exception('Server returned an unexpected response.');
    }

    return Map<String, dynamic>.from(data);
  }
}

Future<Position> getCurrentPosition() async {
  bool serviceEnabled = await Geolocator.isLocationServiceEnabled();
  if (!serviceEnabled) {
    throw Exception('Please enable Location Services on your phone.');
  }

  LocationPermission permission = await Geolocator.checkPermission();
  if (permission == LocationPermission.denied) {
    permission = await Geolocator.requestPermission();
  }
  if (permission == LocationPermission.denied) {
    throw Exception('Location permission was denied.');
  }
  if (permission == LocationPermission.deniedForever) {
    throw Exception(
      'Location permission is permanently denied. Enable it in phone settings.',
    );
  }

  return Geolocator.getCurrentPosition(
    locationSettings: const LocationSettings(
      accuracy: LocationAccuracy.high,
      timeLimit: Duration(seconds: 20),
    ),
  );
}

// ------------------------------------------------------------
// FACULTY GPS ATTENDANCE SCREEN (with Live Countdown & Copy)
// ------------------------------------------------------------

class FacultyGeofenceScreen extends StatefulWidget {
  const FacultyGeofenceScreen({super.key});

  @override
  State<FacultyGeofenceScreen> createState() => _FacultyGeofenceScreenState();
}

class _FacultyGeofenceScreenState extends State<FacultyGeofenceScreen> {
  final sessionController = TextEditingController();
  final courseController = TextEditingController();

  String? activeSessionId;
  String? attendanceCode;
  DateTime? expiresAtTime;
  Timer? _countdownTimer;
  Duration _remaining = Duration.zero;

  String statusMessage = '';
  bool isError = false;
  bool loading = false;

  void _startCountdown(String? isoExpires) {
    _countdownTimer?.cancel();
    if (isoExpires == null) {
      setState(() {
        expiresAtTime = null;
        _remaining = Duration.zero;
      });
      return;
    }

    final parsed = DateTime.tryParse(isoExpires)?.toLocal();
    if (parsed == null) {
      setState(() {
        expiresAtTime = null;
        _remaining = Duration.zero;
      });
      return;
    }

    final difference = parsed.difference(DateTime.now());
    setState(() {
      expiresAtTime = parsed;
      _remaining = difference.isNegative ? Duration.zero : difference;
    });

    if (difference.isNegative || difference == Duration.zero) return;

    _countdownTimer = Timer.periodic(const Duration(seconds: 1), (timer) {
      if (!mounted) {
        timer.cancel();
        return;
      }
      final diff = parsed.difference(DateTime.now());
      if (diff.isNegative) {
        timer.cancel();
        setState(() => _remaining = Duration.zero);
      } else {
        setState(() => _remaining = diff);
      }
    });
  }

  String _formatDuration(Duration d) {
    if (d <= Duration.zero) return 'Expired';
    final mins = d.inMinutes.remainder(60).toString().padLeft(2, '0');
    final secs = d.inSeconds.remainder(60).toString().padLeft(2, '0');
    final hrs = d.inHours;
    return hrs > 0 ? '$hrs:$mins:$secs remaining' : '$mins:$secs remaining';
  }

  Future<void> _copyCode() async {
    if (attendanceCode == null) return;
    await Clipboard.setData(ClipboardData(text: attendanceCode!));
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      const SnackBar(content: Text('6-digit code copied to clipboard!')),
    );
  }

  Future<void> activateSession() async {
    final sessionId = sessionController.text.trim();
    final course = courseController.text.trim();

    if (sessionId.isEmpty || course.isEmpty) {
      setState(() {
        statusMessage = 'Enter both Session ID and Course Code.';
        isError = true;
      });
      return;
    }

    setState(() {
      loading = true;
      statusMessage = '';
      isError = false;
    });

    try {
      await GeofenceApi.post('/sessions', {
        'session_id': sessionId,
        'course_code': course,
      });

      final position = await getCurrentPosition();

      final response = await GeofenceApi.post(
        '/sessions/${Uri.encodeComponent(sessionId)}/activate',
        {
          'latitude': position.latitude,
          'longitude': position.longitude,
          'radius_m': 100,
          'duration_minutes': 30,
        },
      );

      if (!mounted) return;

      setState(() {
        activeSessionId = response['session_id']?.toString();
        attendanceCode = response['attendance_code']?.toString();
        statusMessage = 'GPS Attendance started successfully.';
        isError = false;
      });
      _startCountdown(response['expires_at']?.toString());
    } catch (e) {
      if (!mounted) return;
      setState(() {
        statusMessage = e.toString().replaceFirst('Exception: ', '');
        isError = true;
      });
    } finally {
      if (mounted) setState(() => loading = false);
    }
  }

  Future<void> closeSession() async {
    final sessionId = sessionController.text.trim();
    if (sessionId.isEmpty) {
      setState(() {
        statusMessage = 'Enter the Session ID first.';
        isError = true;
      });
      return;
    }

    setState(() {
      loading = true;
      statusMessage = '';
      isError = false;
    });

    try {
      final response = await GeofenceApi.post(
        '/sessions/${Uri.encodeComponent(sessionId)}/close',
        {},
      );
      if (!mounted) return;
      setState(() {
        if (activeSessionId == sessionId) {
          _countdownTimer?.cancel();
          attendanceCode = null;
          activeSessionId = null;
          expiresAtTime = null;
          _remaining = Duration.zero;
        }
        statusMessage = response['message'].toString();
        isError = false;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        statusMessage = e.toString().replaceFirst('Exception: ', '');
        isError = true;
      });
    } finally {
      if (mounted) setState(() => loading = false);
    }
  }

  @override
  void dispose() {
    _countdownTimer?.cancel();
    sessionController.dispose();
    courseController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: const Text('GPS Attendance'),
        actions: [
          IconButton(
            tooltip: 'View Checked-in Students',
            icon: const Icon(Icons.people),
            onPressed: () {
              Navigator.push(
                context,
                MaterialPageRoute(
                  builder: (_) => FacultyAttendanceDashboard(
                    initialSessionId:
                        activeSessionId ?? sessionController.text.trim(),
                  ),
                ),
              );
            },
          ),
        ],
      ),
      body: ListView(
        padding: const EdgeInsets.all(20),
        children: [
          TextField(
            controller: sessionController,
            decoration: const InputDecoration(
              labelText: 'Session ID',
              hintText: 'e.g. CS101-2026-12-30',
              border: OutlineInputBorder(),
              prefixIcon: Icon(Icons.tag),
            ),
          ),
          const SizedBox(height: 15),
          TextField(
            controller: courseController,
            decoration: const InputDecoration(
              labelText: 'Course Code',
              hintText: 'e.g. CS101',
              border: OutlineInputBorder(),
              prefixIcon: Icon(Icons.book),
            ),
          ),
          const SizedBox(height: 14),
          const Text(
            'Your current device GPS location will be used as the lecture hall centre (100m radius, 30 min duration).',
            style: TextStyle(color: Colors.blueGrey),
          ),
          const SizedBox(height: 18),
          FilledButton.icon(
            onPressed: loading ? null : activateSession,
            icon: const Icon(Icons.play_arrow),
            label: const Text('START GPS ATTENDANCE'),
          ),
          const SizedBox(height: 10),
          OutlinedButton.icon(
            onPressed: loading ? null : closeSession,
            icon: const Icon(Icons.stop),
            label: const Text('CLOSE ATTENDANCE'),
          ),
          if (loading) ...[
            const SizedBox(height: 20),
            const Center(child: CircularProgressIndicator()),
          ],
          if (attendanceCode != null) ...[
            const SizedBox(height: 24),
            Card(
              color: const Color(0xFFE8F5E9),
              elevation: 2,
              child: Padding(
                padding: const EdgeInsets.all(20),
                child: Column(
                  children: [
                    const Text(
                      'SHARE WITH STUDENTS',
                      style: TextStyle(
                        fontWeight: FontWeight.bold,
                        color: Colors.green,
                        letterSpacing: 1.2,
                      ),
                    ),
                    const SizedBox(height: 10),
                    SelectableText(
                      'Session ID: $activeSessionId',
                      style: const TextStyle(fontSize: 16),
                    ),
                    const SizedBox(height: 14),
                    const Text('6-Digit Attendance Code'),
                    const SizedBox(height: 6),
                    Row(
                      mainAxisAlignment: MainAxisAlignment.center,
                      children: [
                        SelectableText(
                          attendanceCode!,
                          style: const TextStyle(
                            fontSize: 40,
                            fontWeight: FontWeight.bold,
                            letterSpacing: 8,
                          ),
                        ),
                        const SizedBox(width: 8),
                        IconButton.filledTonal(
                          tooltip: 'Copy Code',
                          onPressed: _copyCode,
                          icon: const Icon(Icons.copy),
                        ),
                      ],
                    ),
                    if (expiresAtTime != null) ...[
                      const SizedBox(height: 12),
                      Chip(
                        avatar: Icon(
                          Icons.timer,
                          size: 18,
                          color: _remaining.inMinutes < 5
                              ? Colors.red
                              : Colors.green.shade800,
                        ),
                        label: Text(
                          _formatDuration(_remaining),
                          style: TextStyle(
                            fontWeight: FontWeight.bold,
                            color: _remaining.inMinutes < 5
                                ? Colors.red
                                : Colors.green.shade800,
                          ),
                        ),
                        backgroundColor: Colors.white,
                      ),
                    ],
                  ],
                ),
              ),
            ),
          ],
          if (statusMessage.isNotEmpty) ...[
            const SizedBox(height: 16),
            Text(
              statusMessage,
              style: TextStyle(
                color: isError ? Colors.red : Colors.green.shade800,
                fontWeight: FontWeight.w600,
              ),
            ),
          ],
        ],
      ),
    );
  }
}

// ------------------------------------------------------------
// FACULTY LIVE GPS CHECK-IN SUMMARY (with Auto-Refresh)
// ------------------------------------------------------------

class FacultyAttendanceDashboard extends StatefulWidget {
  final String? initialSessionId;
  const FacultyAttendanceDashboard({super.key, this.initialSessionId});

  @override
  State<FacultyAttendanceDashboard> createState() =>
      _FacultyAttendanceDashboardState();
}

class _FacultyAttendanceDashboardState
    extends State<FacultyAttendanceDashboard> {
  late final TextEditingController sessionController;

  bool loading = false;
  bool autoRefresh = false;
  bool _fetchInProgress = false;
  Timer? _refreshTimer;
  String errorMessage = '';
  int totalCheckins = 0;
  List<Map<String, dynamic>> checkins = [];

  @override
  void initState() {
    super.initState();
    sessionController = TextEditingController(
      text: widget.initialSessionId ?? '',
    );
    if (sessionController.text.trim().isNotEmpty) {
      fetchAttendance();
    }
  }

  void _toggleAutoRefresh(bool value) {
    _refreshTimer?.cancel();
    setState(() => autoRefresh = value);
    if (value) {
      _refreshTimer = Timer.periodic(const Duration(seconds: 5), (_) {
        if (!loading && sessionController.text.trim().isNotEmpty) {
          fetchAttendance(silent: true);
        }
      });
    }
  }

  Future<void> fetchAttendance({bool silent = false}) async {
    if (_fetchInProgress) return;

    final sessionId = sessionController.text.trim();
    if (sessionId.isEmpty) {
      setState(() {
        errorMessage = 'Please enter a session ID.';
        checkins = [];
        totalCheckins = 0;
      });
      return;
    }

    _fetchInProgress = true;
    if (!silent) {
      setState(() {
        loading = true;
        errorMessage = '';
      });
    }

    try {
      final data = await GeofenceApi.get(
        '/sessions/${Uri.encodeComponent(sessionId)}/summary',
      );
      if (!mounted) return;

      final rawRows = data['checkins'];
      final List<Map<String, dynamic>> rows = rawRows is List
          ? rawRows
                .whereType<Map>()
                .map((row) => Map<String, dynamic>.from(row))
                .toList()
          : <Map<String, dynamic>>[];

      setState(() {
        checkins = rows;
        totalCheckins = data['total_checkins'] is num
            ? (data['total_checkins'] as num).toInt()
            : rows.length;
        errorMessage = '';
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        errorMessage = e.toString().replaceFirst('Exception: ', '');
        if (!silent) {
          checkins = [];
          totalCheckins = 0;
        }
      });
    } finally {
      _fetchInProgress = false;
      if (mounted && !silent) setState(() => loading = false);
    }
  }

  String formatCheckinTime(dynamic value) {
    if (value == null) return 'Time unavailable';
    final parsed = DateTime.tryParse(value.toString());
    if (parsed == null) return value.toString();
    return parsed.toLocal().toString().split('.').first;
  }

  @override
  void dispose() {
    _refreshTimer?.cancel();
    sessionController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: const Text('GPS Check-in Summary'),
        actions: [
          IconButton(
            icon: const Icon(Icons.refresh),
            tooltip: 'Refresh attendance',
            onPressed: loading ? null : () => fetchAttendance(),
          ),
        ],
      ),
      body: ListView(
        padding: const EdgeInsets.all(16),
        children: [
          TextField(
            controller: sessionController,
            decoration: const InputDecoration(
              labelText: 'Session ID',
              hintText: 'Enter the session ID',
              border: OutlineInputBorder(),
              prefixIcon: Icon(Icons.meeting_room),
            ),
          ),
          const SizedBox(height: 12),
          Row(
            children: [
              Expanded(
                child: FilledButton.icon(
                  onPressed: loading ? null : () => fetchAttendance(),
                  icon: const Icon(Icons.search),
                  label: const Text('VIEW CHECK-INS'),
                ),
              ),
              const SizedBox(width: 12),
              Column(
                children: [
                  const Text('Live (5s)', style: TextStyle(fontSize: 11)),
                  Switch(value: autoRefresh, onChanged: _toggleAutoRefresh),
                ],
              ),
            ],
          ),
          if (loading) ...[
            const SizedBox(height: 20),
            const Center(child: CircularProgressIndicator()),
          ],
          if (errorMessage.isNotEmpty) ...[
            const SizedBox(height: 20),
            Text(errorMessage, style: const TextStyle(color: Colors.red)),
          ],
          if (!loading && errorMessage.isEmpty && checkins.isNotEmpty) ...[
            const SizedBox(height: 20),
            Card(
              child: Padding(
                padding: const EdgeInsets.all(20),
                child: Column(
                  children: [
                    const Icon(Icons.people, size: 40, color: Colors.green),
                    const SizedBox(height: 8),
                    Text(
                      totalCheckins.toString(),
                      style: const TextStyle(
                        fontSize: 32,
                        fontWeight: FontWeight.bold,
                      ),
                    ),
                    const Text('Total Students Present'),
                  ],
                ),
              ),
            ),
            const SizedBox(height: 16),
            ...checkins.asMap().entries.map((entry) {
              final index = entry.key;
              final student = entry.value;
              return Card(
                margin: const EdgeInsets.only(bottom: 10),
                child: ListTile(
                  leading: CircleAvatar(child: Text('${index + 1}')),
                  title: Text(
                    student['name']?.toString() ?? 'Unknown',
                    style: const TextStyle(fontWeight: FontWeight.bold),
                  ),
                  subtitle: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text('Enrollment: ${student['enrollment_no'] ?? 'N/A'}'),
                      Text('Branch: ${student['branch'] ?? 'N/A'}'),
                      Text(
                        'Checked in: ${formatCheckinTime(student['checked_in_at'])}',
                      ),
                    ],
                  ),
                  trailing: const Icon(Icons.check_circle, color: Colors.green),
                ),
              );
            }),
          ],
        ],
      ),
    );
  }
}

// ------------------------------------------------------------
// STUDENT GPS CHECK-IN SCREEN
// ------------------------------------------------------------

class StudentCheckInScreen extends StatefulWidget {
  final String? initialSessionId;
  final String? initialEnrollmentNo;

  const StudentCheckInScreen({
    super.key,
    this.initialSessionId,
    this.initialEnrollmentNo,
  });

  @override
  State<StudentCheckInScreen> createState() => _StudentCheckInScreenState();
}

class _StudentCheckInScreenState extends State<StudentCheckInScreen> {
  late final TextEditingController sessionController;
  late final TextEditingController enrollmentController;
  final codeController = TextEditingController();

  String result = '';
  bool isError = false;
  bool loading = false;

  @override
  void initState() {
    super.initState();
    sessionController = TextEditingController(
      text: widget.initialSessionId ?? '',
    );
    enrollmentController = TextEditingController(
      text: widget.initialEnrollmentNo ?? '',
    );
  }

  Future<void> checkIn() async {
    final sessionId = sessionController.text.trim();
    final enrollment = enrollmentController.text.trim();
    final code = codeController.text.trim();

    if (sessionId.isEmpty || enrollment.isEmpty || code.isEmpty) {
      setState(() {
        result =
            'Please complete Session ID, Enrollment Number, and 6-digit Code.';
        isError = true;
      });
      return;
    }

    if (!RegExp(r'^\d{6}$').hasMatch(code)) {
      setState(() {
        result = 'Enter the 6-digit attendance code.';
        isError = true;
      });
      return;
    }

    setState(() {
      loading = true;
      result = '';
      isError = false;
    });

    try {
      final position = await getCurrentPosition();
      if (position.accuracy <= 0 || position.accuracy > 100) {
        throw Exception(
          'GPS accuracy is too low for check-in. Move to an open area and try again.',
        );
      }

      final response = await GeofenceApi.post(
        '/sessions/${Uri.encodeComponent(sessionId)}/check-in',
        {
          'enrollment_no': enrollment,
          'code': code,
          'latitude': position.latitude,
          'longitude': position.longitude,
          'accuracy_m': position.accuracy,
        },
      );

      if (!mounted) return;

      setState(() {
        result =
            'ATTENDANCE CONFIRMED\n\n'
            'Session: ${response['session_id']}\n'
            'Enrollment: ${response['enrollment_no']}\n'
            'Status: ${response['status']}\n'
            'Time: ${response['checked_in_at']}';
        isError = false;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        result =
            'Check-in failed: ${e.toString().replaceFirst('Exception: ', '')}';
        isError = true;
      });
    } finally {
      if (mounted) setState(() => loading = false);
    }
  }

  @override
  void dispose() {
    sessionController.dispose();
    enrollmentController.dispose();
    codeController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('Mark GPS Attendance')),
      body: ListView(
        padding: const EdgeInsets.all(20),
        children: [
          TextField(
            controller: sessionController,
            decoration: const InputDecoration(
              labelText: 'Session ID',
              border: OutlineInputBorder(),
              prefixIcon: Icon(Icons.tag),
            ),
          ),
          const SizedBox(height: 15),
          TextField(
            controller: enrollmentController,
            decoration: const InputDecoration(
              labelText: 'Your Enrollment Number',
              border: OutlineInputBorder(),
              prefixIcon: Icon(Icons.badge),
            ),
          ),
          const SizedBox(height: 15),
          TextField(
            controller: codeController,
            keyboardType: TextInputType.number,
            maxLength: 6,
            decoration: const InputDecoration(
              labelText: '6-Digit Attendance Code',
              border: OutlineInputBorder(),
              prefixIcon: Icon(Icons.pin),
            ),
          ),
          const SizedBox(height: 10),
          const Text(
            'Your GPS location is requested only when you tap Mark Attendance.',
            style: TextStyle(color: Colors.blueGrey),
          ),
          const SizedBox(height: 18),
          FilledButton.icon(
            onPressed: loading ? null : checkIn,
            icon: const Icon(Icons.check_circle),
            label: const Text('MARK ATTENDANCE'),
          ),
          if (loading) ...[
            const SizedBox(height: 20),
            const Center(child: CircularProgressIndicator()),
          ],
          if (result.isNotEmpty) ...[
            const SizedBox(height: 20),
            Card(
              color: isError ? Colors.red.shade50 : Colors.green.shade50,
              child: Padding(
                padding: const EdgeInsets.all(16),
                child: SelectableText(
                  result,
                  style: TextStyle(
                    color: isError
                        ? Colors.red.shade900
                        : Colors.green.shade900,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
            ),
          ],
        ],
      ),
    );
  }
}
