import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:file_picker/file_picker.dart';

void main() {
  runApp(const AirPulseApp());
}

class AirPulseApp extends StatelessWidget {
  const AirPulseApp({super.key});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'AirPulse',
      debugShowCheckedModeBanner: false,
      theme: ThemeData(
        useMaterial3: true,
        colorScheme: ColorScheme.fromSeed(seedColor: const Color(0xFF00205B)),
        scaffoldBackgroundColor: const Color(0xFFF1F5F9),
      ),
      home: const MainHomeScreen(),
    );
  }
}

class MainHomeScreen extends StatefulWidget {
  const MainHomeScreen({super.key});

  @override
  State<MainHomeScreen> createState() => _MainHomeScreenState();
}

class _MainHomeScreenState extends State<MainHomeScreen> {
  static const String dbUrl =
      'https://storage.googleapis.com/airpulse-icn-data-2026/flight_db.json';

  int _tabIndex = 0;
  bool _loading = true;
  String _updatedAt = '-';
  List<Map<String, dynamic>> _allRecords = [];

  // 전체 운항 필터
  String _ioFilter = '전체';
  String _termFilter = '전체';
  String _standFilter = '';
  String _searchKw = '';
  bool _includeCs = false;
  late DateTime _fromDate;
  late int _fromHour;
  late DateTime _toDate;
  late int _toHour;

  // MY JOB & 설정 상태
  String _jobTermFilter = '전체';
  List<String> _todoKeys = [];
  List<String> _doneKeys = [];
  String _fixedAirlines = '';
  bool _useFixedAirlines = true;
  Timer? _timer;
  final TextEditingController _searchCtrl = TextEditingController();
  final TextEditingController _fixedAlCtrl = TextEditingController();

  @override
  void initState() {
    super.initState();
    _setDefault6Hours();
    _loadPrefs();
    _fetchData();
    _timer = Timer.periodic(const Duration(seconds: 30), (_) => _fetchData(silent: true));
  }

  @override
  void dispose() {
    _timer?.cancel();
    _searchCtrl.dispose();
    _fixedAlCtrl.dispose();
    super.dispose();
  }

  void _setDefault6Hours() {
    final now = DateTime.now();
    _fromDate = DateTime(now.year, now.month, now.day);
    _fromHour = now.hour;
    final end = now.add(const Duration(hours: 6));
    _toDate = DateTime(end.year, end.month, end.day);
    _toHour = end.hour;
  }

  Future<void> _loadPrefs() async {
    final p = await SharedPreferences.getInstance();
    setState(() {
      _todoKeys = p.getStringList('todo_keys') ?? [];
      _doneKeys = p.getStringList('done_keys') ?? [];
      _fixedAirlines = p.getString('fixed_airlines') ?? '';
      _useFixedAirlines = p.getBool('use_fixed_airlines') ?? true;
      _includeCs = p.getBool('include_cs') ?? false;
      _fixedAlCtrl.text = _fixedAirlines;
    });
  }

  Future<void> _savePrefs() async {
    final p = await SharedPreferences.getInstance();
    await p.setStringList('todo_keys', _todoKeys);
    await p.setStringList('done_keys', _doneKeys);
    await p.setString('fixed_airlines', _fixedAirlines);
    await p.setBool('use_fixed_airlines', _useFixedAirlines);
    await p.setBool('include_cs', _includeCs);
  }

  String _fmtHHMM(dynamic raw) {
    final s = (raw ?? '').toString().trim();
    return s.length >= 5 ? s.substring(0, 5) : (s.isEmpty ? '-' : s);
  }

  String _fmtDayMon(Map<String, dynamic> r) {
    final ymd = (r['일자코드'] ?? '').toString();
    if (ymd.length == 8) {
      const mons = ['', 'JAN', 'FEB', 'MAR', 'APR', 'MAY', 'JUN', 'JUL', 'AUG', 'SEP', 'OCT', 'NOV', 'DEC'];
      final m = int.tryParse(ymd.substring(4, 6)) ?? 0;
      final d = ymd.substring(6, 8);
      if (m >= 1 && m <= 12) return '$d/${mons[m]}';
    }
    return (r['일자'] ?? '-').toString();
  }

  String _fmtDayMonFromKey(String k) {
    final prefix = k.split(':').first;
    if (prefix.length == 8) {
      const mons = ['', 'JAN', 'FEB', 'MAR', 'APR', 'MAY', 'JUN', 'JUL', 'AUG', 'SEP', 'OCT', 'NOV', 'DEC'];
      final m = int.tryParse(prefix.substring(4, 6)) ?? 0;
      final d = prefix.substring(6, 8);
      if (m >= 1 && m <= 12) return '$d/${mons[m]}';
    }
    return prefix;
  }

  String _getStandZone(Map<String, dynamic> r) {
    final digits = (r['주기장'] ?? '').toString().replaceAll(RegExp(r'[^0-9]'), '');
    final n = int.tryParse(digits) ?? 0;
    if (n >= 600 && n < 700) return '화물';
    if ((n >= 300 && n < 600) || n >= 700) return '원격';
    if (n >= 200 && n < 300) return 'T2';
    if (n >= 100 && n < 200) return '탑승동';
    if (n >= 1 && n < 100) return 'T1';
    final tm = (r['터미널'] ?? '').toString();
    if (tm == '화물터미널') return '화물';
    if (tm == 'T2') return 'T2';
    if (tm == 'T1') return 'T1';
    return '미배정';
  }

  bool _matchKw(Map<String, dynamic> r, String kw) {
    if (kw.isEmpty) return true;
    final tokens = kw.split(RegExp(r'[\s,]+')).map((e) => e.trim()).where((e) => e.isNotEmpty).toList();
    if (tokens.isEmpty) return true;

    final flt = (r['편명'] ?? '').toString().trim().toUpperCase();
    final dep = (r['출발지'] ?? '').toString().trim().toUpperCase();
    final arr = (r['도착지'] ?? '').toString().trim().toUpperCase();

    return tokens.any((tok) {
      if (RegExp(r'^[A-Z]{3}$').hasMatch(tok)) {
        return dep == tok || arr == tok;
      }
      if (tok.length == 2 || RegExp(r'\d').hasMatch(tok) || tok.length >= 4) {
        return flt.contains(tok);
      }
      return flt.contains(tok) || dep.contains(tok) || arr.contains(tok);
    });
  }

  String _rowKey(Map<String, dynamic> r) {
    final ymd = (r['일자코드'] ?? '').toString().trim();
    final flt = (r['편명'] ?? '').toString().trim().toUpperCase();
    if (ymd.length == 8) return '$ymd:$flt';
    final dd = ymd.length >= 8 ? ymd.substring(6, 8) : '00';
    return '$dd:$flt';
  }

  String _legacyRowKey(Map<String, dynamic> r) {
    final ymd = (r['일자코드'] ?? '').toString().trim();
    final flt = (r['편명'] ?? '').toString().trim().toUpperCase();
    final dd = ymd.length >= 8 ? ymd.substring(6, 8) : '00';
    return '$dd:$flt';
  }

  bool _isInMyJob(Map<String, dynamic> r) {
    final full = _rowKey(r);
    final legacy = _legacyRowKey(r);
    return _todoKeys.contains(full) ||
        _doneKeys.contains(full) ||
        _todoKeys.contains(legacy) ||
        _doneKeys.contains(legacy);
  }

  void _removeFromMyJob(Map<String, dynamic> r) {
    final full = _rowKey(r);
    final legacy = _legacyRowKey(r);
    _todoKeys.remove(full);
    _todoKeys.remove(legacy);
    _doneKeys.remove(full);
    _doneKeys.remove(legacy);
  }

  Future<void> _fetchData({bool silent = false}) async {
    if (!silent) setState(() => _loading = true);
    try {
      final res = await http.get(Uri.parse('$dbUrl?t=${DateTime.now().millisecondsSinceEpoch}'));
      if (res.statusCode == 200) {
        final data = jsonDecode(utf8.decode(res.bodyBytes));
        final List rawList = data['records'] ?? [];
        final parsed = rawList.map((e) => Map<String, dynamic>.from(e)).toList();
        parsed.sort((a, b) {
          final d = (a['일자코드'] ?? '').toString().compareTo((b['일자코드'] ?? '').toString());
          return d != 0 ? d : (a['STD/A'] ?? '99:99').toString().compareTo((b['STD/A'] ?? '99:99').toString());
        });
        setState(() {
          _allRecords = parsed;
          final parts = (data['updated_at'] ?? '-').toString().split(' ');
          _updatedAt = _fmtHHMM(parts.isNotEmpty ? parts.last : '-');
          _loading = false;
        });
      }
    } catch (_) {
      if (!silent) setState(() => _loading = false);
    }
  }

  String _resolveYmdFromCsvDate(String rawDate, String flt) {
    final cleaned = rawDate.replaceAll('"', '').trim();
    if (cleaned.isEmpty) return '';

    final digitsOnly = cleaned.replaceAll(RegExp(r'[^0-9]'), '');
    if (digitsOnly.length == 8) return digitsOnly;

    final ymdMatch = RegExp(r'(\d{4})[-/.](\d{1,2})[-/.](\d{1,2})').firstMatch(cleaned);
    if (ymdMatch != null) {
      final y = ymdMatch.group(1)!;
      final m = ymdMatch.group(2)!.padLeft(2, '0');
      final d = ymdMatch.group(3)!.padLeft(2, '0');
      return '$y$m$d';
    }

    final mdMatch = RegExp(r'(\d{1,2})[-/.](\d{1,2})').firstMatch(cleaned);
    if (mdMatch != null) {
      final m = int.tryParse(mdMatch.group(1)!) ?? 0;
      final d = int.tryParse(mdMatch.group(2)!) ?? 0;
      final mm = m.toString().padLeft(2, '0');
      final dd = d.toString().padLeft(2, '0');

      for (final r in _allRecords) {
        final rYmd = (r['일자코드'] ?? '').toString();
        final rFlt = (r['편명'] ?? '').toString().trim().toUpperCase();
        if (rYmd.length == 8 && rYmd.endsWith('$mm$dd') && rFlt == flt) {
          return rYmd;
        }
      }

      final now = DateTime.now();
      int year = now.year;
      if (now.month == 12 && m == 1) year += 1;
      if (now.month == 1 && m == 12) year -= 1;
      return '$year$mm$dd';
    }

    if (digitsOnly.length == 1 || digitsOnly.length == 2) {
      final dd = digitsOnly.padLeft(2, '0');
      for (final r in _allRecords) {
        final rYmd = (r['일자코드'] ?? '').toString();
        final rFlt = (r['편명'] ?? '').toString().trim().toUpperCase();
        if (rYmd.length == 8 && rYmd.endsWith(dd) && rFlt == flt) {
          return rYmd;
        }
      }
      return dd;
    }

    return '';
  }

  Future<void> _importCsvFile() async {
    final res = await FilePicker.platform.pickFiles(type: FileType.custom, allowedExtensions: ['csv']);
    if (res == null || res.files.single.path == null) return;
    final rawBytes = await File(res.files.single.path!).readAsBytes();
    final rawText = utf8.decode(rawBytes, allowMalformed: true).replaceAll('\uFEFF', '');
    final lines = const LineSplitter().convert(rawText).where((l) => l.trim().isNotEmpty).toList();
    if (lines.isEmpty) return;

    final firstCols = lines.first.split(',').map((e) => e.replaceAll('"', '').trim()).toList();
    int dateIdx = firstCols.indexWhere((h) => ['날짜', '일자코드', '일자', 'DATE'].contains(h.toUpperCase()));
    int fltIdx = firstCols.indexWhere((h) => ['편명', 'FLIGHT', 'FLT'].contains(h.toUpperCase()));
    int ymdCodeIdx = firstCols.indexOf('일자코드');

    final bool hasHeader = dateIdx >= 0 && fltIdx >= 0;
    if (!hasHeader) {
      if (firstCols.length < 2) return;
      dateIdx = 0;
      fltIdx = 1;
    }

    int added = 0;
    setState(() {
      final dataLines = hasHeader ? lines.skip(1) : lines;
      for (final line in dataLines) {
        final cols = line.split(',').map((e) => e.replaceAll('"', '').trim()).toList();
        if (cols.length <= dateIdx || cols.length <= fltIdx) continue;

        final rawDate = (ymdCodeIdx >= 0 && cols.length > ymdCodeIdx && cols[ymdCodeIdx].isNotEmpty)
            ? cols[ymdCodeIdx]
            : cols[dateIdx];
        final flt = cols[fltIdx].toUpperCase();
        if (flt.isEmpty) continue;

        final ymd = _resolveYmdFromCsvDate(rawDate, flt);
        if (ymd.isEmpty) continue;

        final fullKey = '$ymd:$flt';
        final ddKey = ymd.length == 8 ? '${ymd.substring(6, 8)}:$flt' : fullKey;

        final alreadyExists = _todoKeys.contains(fullKey) ||
            _doneKeys.contains(fullKey) ||
            _todoKeys.contains(ddKey) ||
            _doneKeys.contains(ddKey);

        if (!alreadyExists) {
          _todoKeys.add(fullKey);
          added++;
        }
      }
    });
    await _savePrefs();
    if (mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('CSV에서 $added편을 [해야 할 일]에 시간순으로 등록했습니다.')),
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        backgroundColor: const Color(0xFF00205B),
        foregroundColor: Colors.white,
        title: Row(
          children: [
            const Text('✈ AirPulse', style: TextStyle(fontWeight: FontWeight.bold, fontSize: 18)),
            const SizedBox(width: 8),
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
              decoration: BoxDecoration(color: Colors.green, borderRadius: BorderRadius.circular(10)),
              child: Text('LIVE $_updatedAt', style: const TextStyle(fontSize: 11, fontWeight: FontWeight.bold)),
            ),
          ],
        ),
        actions: [
          IconButton(icon: const Icon(Icons.refresh), onPressed: () => _fetchData()),
        ],
      ),
      body: _loading && _allRecords.isEmpty
          ? const Center(child: CircularProgressIndicator())
          : IndexedStack(
              index: _tabIndex,
              children: [_buildAllFlightsTab(), _buildMyJobTab(), _buildSettingsTab()],
            ),
      bottomNavigationBar: NavigationBar(
        selectedIndex: _tabIndex,
        onDestinationSelected: (i) => setState(() => _tabIndex = i),
        destinations: [
          const NavigationDestination(icon: Icon(Icons.flight_takeoff), label: '전체 운항'),
          NavigationDestination(
            icon: Badge(label: Text('${_todoKeys.length}'), child: const Icon(Icons.assignment_turned_in)),
            label: 'MY JOB',
          ),
          const NavigationDestination(icon: Icon(Icons.settings), label: '설정'),
        ],
      ),
    );
  }

  String _fmtDateShort(DateTime d) => '${d.month.toString().padLeft(2, '0')}/${d.day.toString().padLeft(2, '0')}';

  Future<void> _pickDateTime(bool isFrom) async {
    final initDate = isFrom ? _fromDate : _toDate;
    final pickedDate = await showDatePicker(
      context: context,
      initialDate: initDate,
      firstDate: DateTime(2025),
      lastDate: DateTime(2030),
    );
    if (pickedDate == null || !mounted) return;
    final pickedHour = await showDialog<int>(
      context: context,
      builder: (ctx) => SimpleDialog(
        title: Text(isFrom ? 'From 시작 시각 선택' : 'To 종료 시각 선택'),
        children: [
          SizedBox(
            width: 260,
            height: 260,
            child: GridView.count(
              crossAxisCount: 4,
              children: List.generate(24, (h) => TextButton(
                onPressed: () => Navigator.pop(ctx, h),
                child: Text('${h.toString().padLeft(2, '0')}시'),
              )),
            ),
          ),
        ],
      ),
    );
    if (pickedHour != null) {
      setState(() {
        if (isFrom) {
          _fromDate = pickedDate;
          _fromHour = pickedHour;
        } else {
          _toDate = pickedDate;
          _toHour = pickedHour;
        }
      });
    }
  }

  void _applyStandTimeWindow(Map<String, dynamic> r, String stand) {
    DateTime baseDt = DateTime.now();
    final ymd = (r['일자코드'] ?? '').toString().trim();
    final std = _fmtHHMM(r['STD/A']);
    if (ymd.length == 8 && std.contains(':')) {
      final y = int.tryParse(ymd.substring(0, 4)) ?? baseDt.year;
      final m = int.tryParse(ymd.substring(4, 6)) ?? baseDt.month;
      final d = int.tryParse(ymd.substring(6, 8)) ?? baseDt.day;
      final parts = std.split(':');
      final hh = int.tryParse(parts[0]) ?? 0;
      final mm = int.tryParse(parts[1]) ?? 0;
      baseDt = DateTime(y, m, d, hh, mm);
    }
    final fromDt = baseDt.subtract(const Duration(hours: 6));
    final toDt = baseDt.add(const Duration(hours: 6));

    setState(() {
      _tabIndex = 0;
      _standFilter = stand;
      _ioFilter = '전체';
      _termFilter = '전체';
      _searchCtrl.clear();
      _searchKw = '';
      _fromDate = DateTime(fromDt.year, fromDt.month, fromDt.day);
      _fromHour = fromDt.hour;
      _toDate = DateTime(toDt.year, toDt.month, toDt.day);
      _toHour = toDt.hour;
    });

    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text('주기장 $stand 기준 -6시간 ~ +6시간 운항편을 표시합니다.'),
        duration: const Duration(seconds: 2),
      ),
    );
  }

  List<DropdownMenuItem<String>> _buildZoneDropdownItems(Map<String, int> counts, int total) {
    const zones = ['T1', '탑승동', 'T2', '원격', '화물'];
    return [
      DropdownMenuItem(
        value: '전체',
        child: Text('터미널: 전체 ($total편)', style: const TextStyle(fontSize: 12), overflow: TextOverflow.ellipsis),
      ),
      ...zones.map((z) => DropdownMenuItem(
            value: z,
            child: Text('$z (${counts[z] ?? 0}편)', style: const TextStyle(fontSize: 12), overflow: TextOverflow.ellipsis),
          )),
    ];
  }

  Widget _buildAllFlightsTab() {
    final kw = _searchKw.trim().toUpperCase();
    final fixedList = _fixedAirlines.split(',').map((e) => e.trim().toUpperCase()).where((e) => e.isNotEmpty).toList();
    final minKey = '${_fromDate.year}${_fromDate.month.toString().padLeft(2, '0')}${_fromDate.day.toString().padLeft(2, '0')} ${_fromHour.toString().padLeft(2, '0')}';
    final maxKey = '${_toDate.year}${_toDate.month.toString().padLeft(2, '0')}${_toDate.day.toString().padLeft(2, '0')} ${_toHour.toString().padLeft(2, '0')}';

    final baseNoTerm = _allRecords.where((r) {
      if (!_includeCs && r['_is_cs'] == true) return false;
      if (_standFilter.isEmpty && _useFixedAirlines && fixedList.isNotEmpty &&
          !fixedList.contains((r['항공사코드'] ?? '').toString().toUpperCase())) {
        return false;
      }
      if (_standFilter.isNotEmpty &&
          (r['주기장'] ?? '').toString().trim().toUpperCase() != _standFilter.toUpperCase()) {
        return false;
      }
      if (_ioFilter != '전체' && r['구분'] != _ioFilter) return false;
      if (!_matchKw(r, kw)) return false;

      final ymd = (r['일자코드'] ?? '').toString();
      final std = _fmtHHMM(r['STD/A']);
      if (ymd.length == 8 && std.length >= 2 && std != '-') {
        final curKey = '$ymd ${std.substring(0, 2)}';
        if (curKey.compareTo(minKey) < 0 || curKey.compareTo(maxKey) > 0) return false;
      }
      return true;
    }).toList();

    final zoneCounts = <String, int>{'T1': 0, '탑승동': 0, 'T2': 0, '원격': 0, '화물': 0};
    for (final r in baseNoTerm) {
      final z = _getStandZone(r);
      if (zoneCounts.containsKey(z)) {
        zoneCounts[z] = zoneCounts[z]! + 1;
      }
    }

    final filtered = _termFilter == '전체'
        ? baseNoTerm
        : baseNoTerm.where((r) => _getStandZone(r) == _termFilter).toList();

    return Column(
      children: [
        Container(
          color: Colors.white,
          padding: const EdgeInsets.fromLTRB(10, 8, 10, 8),
          child: Column(
            children: [
              TextField(
                controller: _searchCtrl,
                decoration: InputDecoration(
                  hintText: '편명, 공항 검색 (예: 7C, 7C101, LAX)',
                  prefixIcon: const Icon(Icons.search, size: 20),
                  suffixIcon: _searchKw.isNotEmpty
                      ? IconButton(icon: const Icon(Icons.clear, size: 18), onPressed: () { _searchCtrl.clear(); setState(() => _searchKw = ''); })
                      : null,
                  isDense: true,
                  contentPadding: const EdgeInsets.symmetric(vertical: 8),
                  border: OutlineInputBorder(borderRadius: BorderRadius.circular(8)),
                ),
                onChanged: (v) => setState(() => _searchKw = v),
              ),
              const SizedBox(height: 6),
              Row(
                children: [
                  Expanded(
                    child: DropdownButtonFormField<String>(
                      value: _ioFilter,
                      isExpanded: true,
                      isDense: true,
                      decoration: const InputDecoration(contentPadding: EdgeInsets.symmetric(horizontal: 10, vertical: 6), border: OutlineInputBorder()),
                      items: const [
                        DropdownMenuItem(value: '전체', child: Text('구분: 전체', style: TextStyle(fontSize: 12), overflow: TextOverflow.ellipsis)),
                        DropdownMenuItem(value: 'INBOUND', child: Text('IN/B (도착)', style: TextStyle(fontSize: 12), overflow: TextOverflow.ellipsis)),
                        DropdownMenuItem(value: 'OUTBOUND', child: Text('OUT/B (출발)', style: TextStyle(fontSize: 12), overflow: TextOverflow.ellipsis)),
                      ],
                      onChanged: (v) => setState(() => _ioFilter = v ?? '전체'),
                    ),
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: DropdownButtonFormField<String>(
                      value: _termFilter,
                      isExpanded: true,
                      isDense: true,
                      decoration: const InputDecoration(contentPadding: EdgeInsets.symmetric(horizontal: 10, vertical: 6), border: OutlineInputBorder()),
                      items: _buildZoneDropdownItems(zoneCounts, baseNoTerm.length),
                      onChanged: (v) => setState(() => _termFilter = v ?? '전체'),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 6),
              Row(
                children: [
                  Expanded(
                    child: OutlinedButton(
                      onPressed: () => _pickDateTime(true),
                      style: OutlinedButton.styleFrom(padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 6)),
                      child: Text('From ${_fmtDateShort(_fromDate)} ${_fromHour.toString().padLeft(2, '0')}시', style: const TextStyle(fontSize: 12)),
                    ),
                  ),
                  const Padding(padding: EdgeInsets.symmetric(horizontal: 4), child: Text('~')),
                  Expanded(
                    child: OutlinedButton(
                      onPressed: () => _pickDateTime(false),
                      style: OutlinedButton.styleFrom(padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 6)),
                      child: Text('To ${_fmtDateShort(_toDate)} ${_toHour.toString().padLeft(2, '0')}시', style: const TextStyle(fontSize: 12)),
                    ),
                  ),
                  IconButton(
                    icon: const Icon(Icons.restart_alt, color: Color(0xFF00205B)),
                    tooltip: '현재 시각 +6시간으로 초기화',
                    onPressed: () => setState(() {
                      _setDefault6Hours();
                      _ioFilter = '전체';
                      _termFilter = '전체';
                      _standFilter = '';
                      _searchCtrl.clear();
                      _searchKw = '';
                    }),
                  ),
                ],
              ),
              if (_standFilter.isNotEmpty) ...[
                const SizedBox(height: 6),
                Container(
                  width: double.infinity,
                  padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
                  decoration: BoxDecoration(
                    color: const Color(0xFFEFF6FF),
                    borderRadius: BorderRadius.circular(8),
                    border: Border.all(color: const Color(0xFF93C5FD)),
                  ),
                  child: Row(
                    children: [
                      const Icon(Icons.location_on, size: 16, color: Color(0xFF00205B)),
                      const SizedBox(width: 4),
                      Expanded(
                        child: Text(
                          '주기장 $_standFilter 필터 적용 중 (-6h ~ +6h)',
                          style: const TextStyle(fontSize: 12, fontWeight: FontWeight.bold, color: Color(0xFF00205B)),
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                      InkWell(
                        onTap: () => setState(() => _standFilter = ''),
                        child: const Padding(
                          padding: EdgeInsets.symmetric(horizontal: 4, vertical: 2),
                          child: Text('해제 ✕', style: TextStyle(fontSize: 12, fontWeight: FontWeight.bold, color: Colors.red)),
                        ),
                      ),
                    ],
                  ),
                ),
              ],
            ],
          ),
        ),
        Expanded(
          child: ListView.builder(
            itemCount: filtered.length,
            itemBuilder: (_, idx) => _flightTile(filtered[idx]),
          ),
        ),
      ],
    );
  }

  Widget _flightTile(Map<String, dynamic> r) {
    final isIn = r['구분'] == 'INBOUND';
    final bgColor = isIn ? const Color(0xFFF0F9FF) : const Color(0xFFFFFBEB);
    final key = _rowKey(r);
    final inMyJob = _isInMyJob(r);
    final eta = (r['ATD/A'] ?? '').toString().isNotEmpty ? '-' : _fmtHHMM(r['ETD/A']);
    final zone = _getStandZone(r);

    return Card(
      color: bgColor,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(10),
        side: r['_changed'] == true ? const BorderSide(color: Colors.deepOrange, width: 1.5) : BorderSide.none,
      ),
      margin: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
      child: InkWell(
        borderRadius: BorderRadius.circular(10),
        onTap: () => _showFlightDetailSheet(r),
        child: Padding(
          padding: const EdgeInsets.fromLTRB(12, 8, 6, 8),
          child: Row(
            children: [
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        Text('${r['편명']}', style: const TextStyle(fontWeight: FontWeight.bold, fontSize: 15)),
                        const SizedBox(width: 6),
                        Text(isIn ? 'IN/B' : 'OUT/B', style: TextStyle(fontSize: 12, fontWeight: FontWeight.bold, color: isIn ? Colors.blue.shade800 : Colors.orange.shade900)),
                        const SizedBox(width: 6),
                        Text('$zone  주기장${r['주기장'] ?? '-'}', style: const TextStyle(fontSize: 12, fontWeight: FontWeight.bold)),
                        if (r['_changed'] == true) ...[
                          const SizedBox(width: 6),
                          Container(
                            padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 1),
                            decoration: BoxDecoration(color: Colors.deepOrange, borderRadius: BorderRadius.circular(4)),
                            child: const Text('변경', style: TextStyle(color: Colors.white, fontSize: 10, fontWeight: FontWeight.bold)),
                          ),
                        ],
                      ],
                    ),
                    const SizedBox(height: 3),
                    Text('${r['일자']}  ${r['출발지']}-${r['도착지']}', style: const TextStyle(fontSize: 12, fontWeight: FontWeight.w600, color: Colors.black87)),
                    const SizedBox(height: 2),
                    Text('STD ${_fmtHHMM(r['STD/A'])} · ETD $eta · ATD ${_fmtHHMM(r['ATD/A'])}  (${r['현황'] ?? '-'})', style: const TextStyle(fontSize: 11, color: Colors.black54)),
                  ],
                ),
              ),
              IconButton(
                icon: Icon(inMyJob ? Icons.check_circle : Icons.add_circle_outline, color: inMyJob ? Colors.teal : const Color(0xFF00205B)),
                onPressed: () {
                  setState(() {
                    if (inMyJob) {
                      _removeFromMyJob(r);
                    } else {
                      _todoKeys.add(key);
                    }
                  });
                  _savePrefs();
                  ScaffoldMessenger.of(context).showSnackBar(
                    SnackBar(
                      content: Text(inMyJob ? '${r['편명']} MY JOB에서 제거됨' : '${r['편명']} MY JOB에 추가됨'),
                      duration: const Duration(seconds: 1),
                    ),
                  );
                },
              ),
            ],
          ),
        ),
      ),
    );
  }

  void _showFlightDetailSheet(Map<String, dynamic> r) {
    final isIn = r['구분'] == 'INBOUND';
    final eta = (r['ATD/A'] ?? '').toString().isNotEmpty ? '-' : _fmtHHMM(r['ETD/A']);
    final key = _rowKey(r);
    final inMyJob = _isInMyJob(r);
    final zone = _getStandZone(r);
    final standRaw = (r['주기장'] ?? '').toString().trim();
    final hasStand = standRaw.isNotEmpty && standRaw != '-';

    showModalBottomSheet(
      context: context,
      isScrollControlled: true,
      backgroundColor: Colors.white,
      shape: const RoundedRectangleBorder(borderRadius: BorderRadius.vertical(top: Radius.circular(18))),
      builder: (ctx) => SafeArea(
        child: Padding(
          padding: EdgeInsets.fromLTRB(20, 16, 20, MediaQuery.of(ctx).viewPadding.bottom + 28),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  Text('${r['편명']} (${r['항공사명'] ?? r['항공사코드']})', style: const TextStyle(fontSize: 18, fontWeight: FontWeight.bold, color: Color(0xFF00205B))),
                  const Spacer(),
                  IconButton(icon: const Icon(Icons.close), onPressed: () => Navigator.pop(ctx)),
                ],
              ),
              const Divider(),
              _detailRow('운항 일자', '${r['일자']}'),
              _detailRow('구분 / 유형', '${isIn ? 'IN/B (도착)' : 'OUT/B (출발)'} · ${r['여객/화물'] ?? '-'}'),
              Padding(
                padding: const EdgeInsets.symmetric(vertical: 4),
                child: Row(
                  children: [
                    const SizedBox(width: 115, child: Text('구역 / 주기장', style: TextStyle(color: Colors.black54, fontWeight: FontWeight.bold, fontSize: 13))),
                    Expanded(
                      child: Row(
                        children: [
                          Text('$zone · ', style: const TextStyle(fontWeight: FontWeight.bold, fontSize: 14)),
                          if (hasStand)
                            InkWell(
                              borderRadius: BorderRadius.circular(6),
                              onTap: () {
                                Navigator.pop(ctx);
                                _applyStandTimeWindow(r, standRaw);
                              },
                              child: Container(
                                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                                decoration: BoxDecoration(
                                  color: const Color(0xFF00205B),
                                  borderRadius: BorderRadius.circular(6),
                                ),
                                child: Row(
                                  mainAxisSize: MainAxisSize.min,
                                  children: [
                                    Text('주기장 $standRaw', style: const TextStyle(color: Colors.white, fontWeight: FontWeight.bold, fontSize: 13)),
                                    const SizedBox(width: 4),
                                    const Icon(Icons.schedule, size: 14, color: Colors.lightBlueAccent),
                                  ],
                                ),
                              ),
                            )
                          else
                            const Text('주기장 -', style: TextStyle(fontWeight: FontWeight.bold, fontSize: 14)),
                        ],
                      ),
                    ),
                  ],
                ),
              ),
              _detailRow('노선', '${r['출발지']} → ${r['도착지']}'),
              _detailRow('등록기호 / 기종', '${r['등록기호'] ?? '-'} / ${r['기종'] ?? '-'}'),
              _detailRow('STD / ETD / ATD', '${_fmtHHMM(r['STD/A'])}  /  $eta  /  ${_fmtHHMM(r['ATD/A'])}'),
              _detailRow('운항 현황', '${r['현황'] ?? '-'}'),
              const SizedBox(height: 14),
              SizedBox(
                width: double.infinity,
                child: ElevatedButton.icon(
                  onPressed: () {
                    setState(() {
                      if (inMyJob) {
                        _removeFromMyJob(r);
                      } else {
                        _todoKeys.add(key);
                      }
                    });
                    _savePrefs();
                    Navigator.pop(ctx);
                  },
                  icon: Icon(inMyJob ? Icons.remove_circle_outline : Icons.add),
                  label: Text(inMyJob ? 'MY JOB에서 제거' : 'MY JOB 해야 할 일에 추가'),
                  style: ElevatedButton.styleFrom(
                    backgroundColor: inMyJob ? Colors.red.shade600 : const Color(0xFF00205B),
                    foregroundColor: Colors.white,
                    padding: const EdgeInsets.symmetric(vertical: 12),
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _detailRow(String label, String val) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 4),
      child: Row(
        children: [
          SizedBox(width: 115, child: Text(label, style: const TextStyle(color: Colors.black54, fontWeight: FontWeight.bold, fontSize: 13))),
          Expanded(child: Text(val, style: const TextStyle(fontWeight: FontWeight.bold, fontSize: 14))),
        ],
      ),
    );
  }

  Map<String, dynamic>? _findRecordForKey(
    String k,
    Map<String, Map<String, dynamic>> byFullKey,
    Map<String, Map<String, dynamic>> byLegacyKey,
  ) {
    return byFullKey[k] ?? byLegacyKey[k];
  }

  int _compareKeysByDateTime(
    String a,
    String b,
    Map<String, Map<String, dynamic>> byFullKey,
    Map<String, Map<String, dynamic>> byLegacyKey,
  ) {
    final ra = _findRecordForKey(a, byFullKey, byLegacyKey);
    final rb = _findRecordForKey(b, byFullKey, byLegacyKey);

    final ymdA = ra != null
        ? (ra['일자코드'] ?? '').toString()
        : (a.split(':').first.length == 8 ? a.split(':').first : '999999${a.split(':').first}');
    final ymdB = rb != null
        ? (rb['일자코드'] ?? '').toString()
        : (b.split(':').first.length == 8 ? b.split(':').first : '999999${b.split(':').first}');

    final dCmp = ymdA.compareTo(ymdB);
    if (dCmp != 0) return dCmp;

    final stdA = ra != null ? _fmtHHMM(ra['STD/A']) : '99:99';
    final stdB = rb != null ? _fmtHHMM(rb['STD/A']) : '99:99';
    final tCmp = (stdA == '-' ? '99:99' : stdA).compareTo(stdB == '-' ? '99:99' : stdB);
    if (tCmp != 0) return tCmp;

    return a.compareTo(b);
  }

  Widget _buildMyJobTab() {
    final byFullKey = <String, Map<String, dynamic>>{};
    final byLegacyKey = <String, Map<String, dynamic>>{};
    for (final r in _allRecords) {
      byFullKey.putIfAbsent(_rowKey(r), () => r);
      byLegacyKey.putIfAbsent(_legacyRowKey(r), () => r);
    }

    final jobZoneCounts = <String, int>{'T1': 0, '탑승동': 0, 'T2': 0, '원격': 0, '화물': 0};
    final allJobKeys = [..._todoKeys, ..._doneKeys];
    for (final k in allJobKeys) {
      final r = _findRecordForKey(k, byFullKey, byLegacyKey);
      if (r != null) {
        final z = _getStandZone(r);
        if (jobZoneCounts.containsKey(z)) {
          jobZoneCounts[z] = jobZoneCounts[z]! + 1;
        }
      }
    }

    bool matchTerm(String k) {
      if (_jobTermFilter == '전체') return true;
      final r = _findRecordForKey(k, byFullKey, byLegacyKey);
      return r == null || _getStandZone(r) == _jobTermFilter;
    }

    final todos = _todoKeys.where(matchTerm).toList()
      ..sort((a, b) => _compareKeysByDateTime(a, b, byFullKey, byLegacyKey));
    final dones = _doneKeys.where(matchTerm).toList()
      ..sort((a, b) => _compareKeysByDateTime(a, b, byFullKey, byLegacyKey));

    return Column(
      children: [
        Container(
          color: Colors.white,
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
          child: Row(
            children: [
              ElevatedButton.icon(
                onPressed: _importCsvFile,
                icon: const Icon(Icons.folder_open, size: 18),
                label: const Text('CSV 불러오기', style: TextStyle(fontSize: 13, fontWeight: FontWeight.bold)),
                style: ElevatedButton.styleFrom(backgroundColor: const Color(0xFF00205B), foregroundColor: Colors.white),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: DropdownButtonFormField<String>(
                  value: _jobTermFilter,
                  isExpanded: true,
                  isDense: true,
                  decoration: const InputDecoration(contentPadding: EdgeInsets.symmetric(horizontal: 10, vertical: 8), border: OutlineInputBorder()),
                  items: _buildZoneDropdownItems(jobZoneCounts, allJobKeys.length),
                  onChanged: (v) => setState(() => _jobTermFilter = v ?? '전체'),
                ),
              ),
            ],
          ),
        ),
        Expanded(
          child: Row(
            children: [
              Expanded(flex: 2, child: _kanbanColumn('해야 할 일 (${todos.length})', Colors.blue.shade100, todos, byFullKey, byLegacyKey, true)),
              const VerticalDivider(width: 1),
              Expanded(flex: 1, child: _kanbanColumn('완료한 일 (${dones.length})', Colors.green.shade100, dones, byFullKey, byLegacyKey, false)),
            ],
          ),
        ),
      ],
    );
  }

  Widget _kanbanColumn(
    String title,
    Color headerBg,
    List<String> keys,
    Map<String, Map<String, dynamic>> byFullKey,
    Map<String, Map<String, dynamic>> byLegacyKey,
    bool isTodo,
  ) {
    return Column(
      children: [
        Container(
          width: double.infinity,
          color: headerBg,
          padding: const EdgeInsets.symmetric(vertical: 8, horizontal: 6),
          child: Text(title, textAlign: TextAlign.center, style: const TextStyle(fontWeight: FontWeight.bold, fontSize: 13)),
        ),
        Expanded(
          child: ListView.builder(
            itemCount: keys.length,
            itemBuilder: (_, i) {
              final k = keys[i];
              final r = _findRecordForKey(k, byFullKey, byLegacyKey);
              final flt = r != null ? '${r['편명']}' : k.split(':').last;
              final dayMon = r != null ? _fmtDayMon(r) : _fmtDayMonFromKey(k);
              final zone = r != null ? _getStandZone(r) : '-';
              final stand = r != null ? '${r['주기장'] ?? '-'}' : '-';
              final std = r != null ? _fmtHHMM(r['STD/A']) : '-';
              final etd = r != null ? ((r['ATD/A'] ?? '').toString().isNotEmpty ? '-' : _fmtHHMM(r['ETD/A'])) : '-';
              final isIn = r?['구분'] == 'INBOUND';

              return Dismissible(
                key: ValueKey('${isTodo ? 'todo' : 'done'}_$k'),
                direction: isTodo ? DismissDirection.startToEnd : DismissDirection.endToStart,
                onDismissed: (_) {
                  setState(() {
                    if (isTodo) {
                      _todoKeys.remove(k);
                      if (!_doneKeys.contains(k)) _doneKeys.insert(0, k);
                    } else {
                      _doneKeys.remove(k);
                      if (!_todoKeys.contains(k)) _todoKeys.add(k);
                    }
                  });
                  _savePrefs();
                },
                background: Container(
                  color: isTodo ? Colors.teal : Colors.orange,
                  alignment: isTodo ? Alignment.centerLeft : Alignment.centerRight,
                  padding: const EdgeInsets.symmetric(horizontal: 12),
                  child: Icon(isTodo ? Icons.check : Icons.undo, color: Colors.white),
                ),
                child: Card(
                  color: isIn ? const Color(0xFFF0F9FF) : const Color(0xFFFFFBEB),
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(8),
                    side: r?['_changed'] == true ? const BorderSide(color: Colors.deepOrange, width: 1.5) : BorderSide.none,
                  ),
                  margin: const EdgeInsets.symmetric(horizontal: 5, vertical: 3),
                  child: InkWell(
                    borderRadius: BorderRadius.circular(8),
                    onTap: r != null ? () => _showFlightDetailSheet(r) : null,
                    child: SizedBox(
                      width: double.infinity,
                      child: Padding(
                        padding: const EdgeInsets.all(8),
                        child: isTodo
                            ? Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  Row(
                                    mainAxisAlignment: MainAxisAlignment.spaceBetween,
                                    children: [
                                      Expanded(
                                        child: Text(
                                          flt,
                                          maxLines: 1,
                                          softWrap: false,
                                          overflow: TextOverflow.ellipsis,
                                          style: const TextStyle(fontWeight: FontWeight.bold, fontSize: 15),
                                        ),
                                      ),
                                      const SizedBox(width: 4),
                                      Text(
                                        dayMon,
                                        maxLines: 1,
                                        softWrap: false,
                                        style: const TextStyle(fontSize: 12, fontWeight: FontWeight.bold, color: Colors.black54),
                                      ),
                                    ],
                                  ),
                                  const SizedBox(height: 3),
                                  Text(
                                    '$zone · 주기장 $stand',
                                    maxLines: 1,
                                    softWrap: false,
                                    overflow: TextOverflow.ellipsis,
                                    style: const TextStyle(fontSize: 12, fontWeight: FontWeight.bold, color: Color(0xFF00205B)),
                                  ),
                                  const SizedBox(height: 2),
                                  Text(
                                    'STD $std · ETD $etd',
                                    maxLines: 1,
                                    softWrap: false,
                                    overflow: TextOverflow.ellipsis,
                                    style: const TextStyle(fontSize: 11, color: Colors.black87),
                                  ),
                                ],
                              )
                            : Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  Text(
                                    flt,
                                    maxLines: 1,
                                    softWrap: false,
                                    overflow: TextOverflow.ellipsis,
                                    style: const TextStyle(fontWeight: FontWeight.bold, fontSize: 13),
                                  ),
                                  const SizedBox(height: 2),
                                  Text(
                                    dayMon,
                                    maxLines: 1,
                                    softWrap: false,
                                    overflow: TextOverflow.ellipsis,
                                    style: const TextStyle(fontSize: 11, color: Colors.black54),
                                  ),
                                  const SizedBox(height: 2),
                                  Text(
                                    '주기장 $stand',
                                    maxLines: 1,
                                    softWrap: false,
                                    overflow: TextOverflow.ellipsis,
                                    style: const TextStyle(fontSize: 11, fontWeight: FontWeight.bold, color: Color(0xFF00205B)),
                                  ),
                                ],
                              ),
                      ),
                    ),
                  ),
                ),
              );
            },
          ),
        ),
      ],
    );
  }

  Widget _buildSettingsTab() {
    return ListView(
      padding: const EdgeInsets.all(16),
      children: [
        const Text('기본 고정 항공사 필터 (쉼표 구분)', style: TextStyle(fontWeight: FontWeight.bold, fontSize: 13)),
        const SizedBox(height: 6),
        Row(
          children: [
            Expanded(
              child: TextField(
                controller: _fixedAlCtrl,
                decoration: const InputDecoration(hintText: '예: KE, OZ (비워두면 전체 표시)', isDense: true, border: OutlineInputBorder()),
              ),
            ),
            const SizedBox(width: 8),
            ElevatedButton(
              onPressed: () {
                setState(() => _fixedAirlines = _fixedAlCtrl.text.trim().toUpperCase());
                _savePrefs();
                ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('기본 항공사 설정이 저장되었습니다.')));
              },
              child: const Text('저장'),
            ),
          ],
        ),
        SwitchListTile(
          title: const Text('전체 운항에서 고정 항공사 필터 적용'),
          value: _useFixedAirlines,
          onChanged: (v) {
            setState(() => _useFixedAirlines = v);
            _savePrefs();
          },
        ),
        SwitchListTile(
          title: const Text('전체 운항에서 코드쉐어 편명 포함'),
          value: _includeCs,
          onChanged: (v) {
            setState(() => _includeCs = v);
            _savePrefs();
          },
        ),
        const Divider(),
        ListTile(
          leading: const Icon(Icons.copy, color: Color(0xFF00205B)),
          title: const Text('MY JOB 작업 현황 카톡 공유용 복사'),
          subtitle: const Text('완료한 일과 남은 일 목록을 텍스트로 복사'),
          onTap: () {
            final byFullKey = <String, Map<String, dynamic>>{};
            final byLegacyKey = <String, Map<String, dynamic>>{};
            for (final r in _allRecords) {
              byFullKey.putIfAbsent(_rowKey(r), () => r);
              byLegacyKey.putIfAbsent(_legacyRowKey(r), () => r);
            }
            String fmtJob(String k) {
              final r = _findRecordForKey(k, byFullKey, byLegacyKey);
              if (r == null) return k;
              return '${r['편명']}(${_fmtDayMon(r)} ${_fmtHHMM(r['STD/A'])} ${_getStandZone(r)} ${r['주기장'] ?? '-'})';
            }
            final sortedDone = [..._doneKeys]..sort((a, b) => _compareKeysByDateTime(a, b, byFullKey, byLegacyKey));
            final sortedTodo = [..._todoKeys]..sort((a, b) => _compareKeysByDateTime(a, b, byFullKey, byLegacyKey));
            final summary = '[AirPulse MY JOB 현황]\n'
                '✅ 완료 (${sortedDone.length}편): ${sortedDone.map(fmtJob).join(', ')}\n'
                '⏳ 남은 일 (${sortedTodo.length}편): ${sortedTodo.map(fmtJob).join(', ')}';
            Clipboard.setData(ClipboardData(text: summary));
            ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('작업 현황이 클립보드에 복사되었습니다.')));
          },
        ),
        ListTile(
          leading: const Icon(Icons.delete_sweep, color: Colors.red),
          title: const Text('MY JOB 완료한 일 모두 비우기'),
          onTap: () {
            setState(() => _doneKeys.clear());
            _savePrefs();
          },
        ),
        ListTile(
          leading: const Icon(Icons.restart_alt, color: Colors.red),
          title: const Text('MY JOB 전체 초기화 (해야 할 일 + 완료한 일)'),
          onTap: () {
            setState(() {
              _todoKeys.clear();
              _doneKeys.clear();
            });
            _savePrefs();
          },
        ),
      ],
    );
  }
}