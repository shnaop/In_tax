import 'dart:convert';
import 'dart:math';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:geolocator/geolocator.dart';
import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:url_launcher/url_launcher.dart';

void main() {
  runApp(const IncheonTaxiApp());
}

class IncheonTaxiApp extends StatelessWidget {
  const IncheonTaxiApp({super.key});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: '인천 택시 수요 레이더',
      debugShowCheckedModeBanner: false,
      theme: ThemeData(
        brightness: Brightness.dark,
        scaffoldBackgroundColor: const Color(0xFF0F172A),
        colorScheme: ColorScheme.fromSeed(
          seedColor: const Color(0xFF38BDF8),
          brightness: Brightness.dark,
        ),
        useMaterial3: true,
      ),
      home: const DemandRadarPage(),
    );
  }
}

class DemandSpot {
  final String name;
  final String dong;
  final double lat;
  final double lng;
  final double lodgingScore;
  final Map<String, dynamic> hourlyAvg;

  double distanceKm = 0.0; // 항상 '내 현재 위치' 기준 거리 유지
  int baseScore = 0;
  double finalScore = 0.0;

  DemandSpot({
    required this.name,
    required this.dong,
    required this.lat,
    required this.lng,
    required this.lodgingScore,
    required this.hourlyAvg,
  });

  factory DemandSpot.fromJson(Map<String, dynamic> json) {
    return DemandSpot(
      name: json['name'],
      dong: json['dong'],
      lat: (json['lat'] as num).toDouble(),
      lng: (json['lng'] as num).toDouble(),
      lodgingScore: (json['lodging_score'] as num).toDouble(),
      hourlyAvg: json['hourly_avg'] as Map<String, dynamic>,
    );
  }
}

// 팝업에서 원본 distanceKm를 훼손하지 않기 위한 래퍼 클래스
class _NearbySpotInfo {
  final DemandSpot spot;
  final double distFromSelected;

  _NearbySpotInfo({required this.spot, required this.distFromSelected});
}

class DemandRadarPage extends StatefulWidget {
  const DemandRadarPage({super.key});

  @override
  State<DemandRadarPage> createState() => _DemandRadarPageState();
}

class _DemandRadarPageState extends State<DemandRadarPage> {
  // 거리 페널티 가중치 (기존 2.0 -> 6.0으로 상향: 가까운 동네 우선 반영)
  static const double _distancePenaltyPerKm = 6.0;
  static const double _nearbyFilterRadiusKm = 5.0;

  List<DemandSpot> _spots = [];
  String _updatedPeriod = '';
  double _myLat = 37.4562; // 기본: 인천 남동구 만수동
  double _myLng = 126.7261;
  String _gpsStatus = '기본 위치 (만수동)';
  String _weatherText = '날씨 확인 전 (기본 가중치 1.0)';
  double _weatherWeight = 1.0;
  bool _isLoading = false;
  bool _filterOnly5km = false; // 반경 5km 이내 필터 상태
  String _kmaKey = '';

  @override
  void initState() {
    super.initState();
    _initApp();
  }

  Future<void> _initApp() async {
    await _loadPrefs();
    await _loadAvgData();
    await _refreshAll();
  }

  Future<void> _loadPrefs() async {
    final prefs = await SharedPreferences.getInstance();
    setState(() {
      _kmaKey = prefs.getString('kma_api_key') ?? '';
    });
  }

  Future<void> _loadAvgData() async {
    final raw = await rootBundle.loadString('assets/demand_avg.json');
    final data = jsonDecode(raw) as Map<String, dynamic>;
    final list = (data['spots'] as List)
        .map((e) => DemandSpot.fromJson(e as Map<String, dynamic>))
        .toList();

    setState(() {
      _updatedPeriod = data['updated_period'] ?? '2년 평균';
      _spots = list;
    });
    _recalculateScores();
  }

  Future<void> _refreshAll() async {
    setState(() => _isLoading = true);
    await _getCurrentLocation();
    if (_kmaKey.trim().isNotEmpty) {
      await _fetchKmaWeather();
    }
    _recalculateScores();
    setState(() => _isLoading = false);
  }

  Future<void> _getCurrentLocation() async {
    try {
      bool serviceEnabled = await Geolocator.isLocationServiceEnabled();
      if (!serviceEnabled) {
        setState(() => _gpsStatus = 'GPS 꺼짐 (기본 만수동 기준)');
        return;
      }

      LocationPermission permission = await Geolocator.checkPermission();
      if (permission == LocationPermission.denied) {
        permission = await Geolocator.requestPermission();
        if (permission == LocationPermission.denied) {
          setState(() => _gpsStatus = '위치 권한 거부됨');
          return;
        }
      }
      if (permission == LocationPermission.deniedForever) {
        setState(() => _gpsStatus = '위치 권한 영구 거부됨');
        return;
      }

      final pos = await Geolocator.getCurrentPosition(
        locationSettings: const LocationSettings(accuracy: LocationAccuracy.high),
      );
      setState(() {
        _myLat = pos.latitude;
        _myLng = pos.longitude;
        _gpsStatus =
            'GPS 수신 중 (${_myLat.toStringAsFixed(4)}, ${_myLng.toStringAsFixed(4)})';
      });
    } catch (e) {
      setState(() => _gpsStatus = 'GPS 오류 - 기본 만수동 기준');
    }
  }

  Future<void> _fetchKmaWeather() async {
    try {
      final now = DateTime.now();
      final target =
          now.minute < 40 ? now.subtract(const Duration(hours: 1)) : now;
      final baseDate =
          '${target.year}${target.month.toString().padLeft(2, '0')}${target.day.toString().padLeft(2, '0')}';
      final baseTime = '${target.hour.toString().padLeft(2, '0')}00';

      final encodedKey = _kmaKey.contains('%')
          ? _kmaKey.trim()
          : Uri.encodeComponent(_kmaKey.trim());

      final uri = Uri.parse(
        'https://apis.data.go.kr/1360000/VilageFcstInfoService_2.0/getUltraSrtNcst'
        '?serviceKey=$encodedKey&pageNo=1&numOfRows=20&dataType=JSON'
        '&base_date=$baseDate&base_time=$baseTime&nx=56&ny=124',
      );

      final res = await http.get(uri).timeout(const Duration(seconds: 8));
      if (res.statusCode == 200) {
        final json = jsonDecode(res.body);
        final items = json['response']?['body']?['items']?['item'] as List?;
        if (items != null) {
          int pty = 0;
          double t1h = 15.0;
          for (final item in items) {
            if (item['category'] == 'PTY') {
              pty = int.tryParse(item['obsrValue'].toString()) ?? 0;
            }
            if (item['category'] == 'T1H') {
              t1h = double.tryParse(item['obsrValue'].toString()) ?? 15.0;
            }
          }

          double w = 1.0;
          String desc = '맑음/흐림';
          if (pty == 1 || pty == 2 || pty == 5 || pty == 6) {
            w = 1.35;
            desc = '비 (수요 급증)';
          } else if (pty == 3 || pty == 7) {
            w = 1.50;
            desc = '눈 (초고수요)';
          }
          if (t1h <= 0 || t1h >= 33) {
            w *= 1.15;
            desc += ' · 극한기온';
          }

          setState(() {
            _weatherWeight = w;
            _weatherText =
                '$desc (${t1h.toStringAsFixed(1)}℃) · 가중치 x${w.toStringAsFixed(2)}';
          });
          return;
        }
      }
      setState(() {
        _weatherWeight = 1.0;
        _weatherText = '기상청 응답 확인 필요 (기본 가중치 1.0)';
      });
    } catch (_) {
      setState(() {
        _weatherWeight = 1.0;
        _weatherText = '날씨 조회 실패 (기본 가중치 1.0)';
      });
    }
  }

  int _getClosestHourScore(Map<String, dynamic> hourMap, int currentHour) {
    if (hourMap.containsKey('$currentHour')) {
      return (hourMap['$currentHour'] as num).toInt();
    }
    int closestKey = 0;
    int minDiff = 99;
    for (final k in hourMap.keys) {
      final h = int.tryParse(k) ?? 0;
      final diff = (h - currentHour).abs();
      if (diff < minDiff) {
        minDiff = diff;
        closestKey = h;
      }
    }
    return (hourMap['$closestKey'] as num).toInt();
  }

  double _calcDistanceKm(double lat1, double lon1, double lat2, double lon2) {
    const r = 6371.0;
    final dLat = (lat2 - lat1) * pi / 180;
    final dLon = (lon2 - lon1) * pi / 180;
    final a = sin(dLat / 2) * sin(dLat / 2) +
        cos(lat1 * pi / 180) *
            cos(lat2 * pi / 180) *
            sin(dLon / 2) *
            sin(dLon / 2);
    return r * 2 * atan2(sqrt(a), sqrt(1 - a));
  }

  void _recalculateScores() {
    final now = DateTime.now();
    final isWeekend = (now.weekday == DateTime.friday && now.hour >= 20) ||
        now.weekday == DateTime.saturday ||
        now.weekday == DateTime.sunday;
    final dayKey = isWeekend ? 'weekend' : 'weekday';

    for (final s in _spots) {
      final hourMap = s.hourlyAvg[dayKey] as Map<String, dynamic>;
      s.baseScore = _getClosestHourScore(hourMap, now.hour);
      s.distanceKm = _calcDistanceKm(_myLat, _myLng, s.lat, s.lng);
      s.finalScore = (s.baseScore * s.lodgingScore * _weatherWeight) -
          (s.distanceKm * _distancePenaltyPerKm);
    }

    _spots.sort((a, b) => b.finalScore.compareTo(a.finalScore));
    setState(() {});
  }

  Future<void> _openNaverMap(DemandSpot spot) async {
    final name = Uri.encodeComponent(spot.name);
    final naverUrl = Uri.parse(
        'nmap://route/car?dlat=${spot.lat}&dlng=${spot.lng}&dname=$name&appname=com.incheon.taxi');
    if (await canLaunchUrl(naverUrl)) {
      await launchUrl(naverUrl, mode: LaunchMode.externalApplication);
    } else {
      final webUrl = Uri.parse('https://map.naver.com/v5/search/$name');
      await launchUrl(webUrl, mode: LaunchMode.externalApplication);
    }
  }

  void _openKeyDialog() {
    final ctrl = TextEditingController(text: _kmaKey);
    showDialog(
      context: context,
      builder: (_) => AlertDialog(
        title: const Text('기상청 API 인증키 설정'),
        content: TextField(
          controller: ctrl,
          decoration: const InputDecoration(
            hintText: '공공데이터포털 일반 인증키 입력',
            helperText: '조회 일자는 자동 계산되므로 입력 불필요',
          ),
        ),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(context), child: const Text('취소')),
          ElevatedButton(
            onPressed: () async {
              final prefs = await SharedPreferences.getInstance();
              await prefs.setString('kma_api_key', ctrl.text.trim());
              setState(() => _kmaKey = ctrl.text.trim());
              if (mounted) Navigator.pop(context);
              _refreshAll();
            },
            child: const Text('저장 및 갱신'),
          ),
        ],
      ),
    );
  }

  // [버그 수정 완료] 원본 spot.distanceKm를 덮어쓰지 않고 별도 거리 값 사용
  void _showNearbyAnalysis(DemandSpot selectedSpot) {
    final nearbySpots = _spots
        .where((s) => s.name != selectedSpot.name)
        .map((s) => _NearbySpotInfo(
              spot: s,
              distFromSelected: _calcDistanceKm(
                selectedSpot.lat,
                selectedSpot.lng,
                s.lat,
                s.lng,
              ),
            ))
        .where((info) => info.distFromSelected <= 7.0)
        .toList()
      ..sort((a, b) => a.distFromSelected.compareTo(b.distFromSelected));

    showDialog(
      context: context,
      builder: (_) => AlertDialog(
        title: Text('${selectedSpot.name} 주변 권역 분석'),
        content: SizedBox(
          width: double.maxFinite,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(
                '기준 거점: ${selectedSpot.name} (${selectedSpot.dong})\n(반경 7km 이내 주요 인접 거점 · 가까운 순)',
                style: const TextStyle(fontSize: 12, color: Colors.white70),
              ),
              const SizedBox(height: 12),
              Flexible(
                child: nearbySpots.isEmpty
                    ? const Center(child: Text('반경 7km 내 추가 데이터가 없습니다.'))
                    : ListView.builder(
                        shrinkWrap: true,
                        itemCount: nearbySpots.length,
                        itemBuilder: (context, index) {
                          final info = nearbySpots[index];
                          final nSpot = info.spot;
                          return Card(
                            color: const Color(0xFF334155),
                            margin: const EdgeInsets.only(bottom: 8),
                            child: ListTile(
                              title: Text(nSpot.name),
                              subtitle: Text(
                                '${nSpot.dong} · 거점 간 ${info.distFromSelected.toStringAsFixed(1)}km',
                              ),
                              trailing: Text(
                                '${nSpot.finalScore.toStringAsFixed(0)}점',
                                style: const TextStyle(
                                  fontWeight: FontWeight.bold,
                                  color: Color(0xFF38BDF8),
                                ),
                              ),
                            ),
                          );
                        },
                      ),
              ),
            ],
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: const Text('닫기'),
          ),
          ElevatedButton(
            onPressed: () {
              Navigator.pop(context);
              _openNaverMap(selectedSpot);
            },
            child: const Text('선택 거점 네이버 길안내'),
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final now = DateTime.now();
    // 필터 상태에 따라 표시할 리스트 결정
    final visibleSpots = _filterOnly5km
        ? _spots.where((s) => s.distanceKm <= _nearbyFilterRadiusKm).toList()
        : _spots;

    return Scaffold(
      appBar: AppBar(
        title: const Text('인천 택시 수요 레이더'),
        backgroundColor: const Color(0xFF1E293B),
        actions: [
          IconButton(
              icon: const Icon(Icons.key),
              onPressed: _openKeyDialog,
              tooltip: '기상청 키 설정'),
          IconButton(
              icon: const Icon(Icons.refresh),
              onPressed: _refreshAll,
              tooltip: '새로고침'),
        ],
      ),
      body: Column(
        children: [
          Container(
            width: double.infinity,
            padding: const EdgeInsets.all(14),
            color: const Color(0xFF1E293B),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  '기준: $_updatedPeriod  |  현재 ${now.hour}시  |  거리 가중치 x$_distancePenaltyPerKm',
                  style: const TextStyle(fontSize: 12, color: Colors.white70),
                ),
                const SizedBox(height: 4),
                Text('📍 $_gpsStatus',
                    style: const TextStyle(
                        fontSize: 13, fontWeight: FontWeight.w500)),
                const SizedBox(height: 4),
                Text('☁️ $_weatherText',
                    style: const TextStyle(
                        fontSize: 13, color: Color(0xFF38BDF8))),
                const SizedBox(height: 10),
                // 내 주변 반경 5km 이내 필터 버튼
                Row(
                  children: [
                    ChoiceChip(
                      label: Text('전체 거점 (${_spots.length})'),
                      selected: !_filterOnly5km,
                      onSelected: (_) => setState(() => _filterOnly5km = false),
                    ),
                    const SizedBox(width: 8),
                    ChoiceChip(
                      label: Text(
                        '내 반경 5km 이내 (${_spots.where((s) => s.distanceKm <= _nearbyFilterRadiusKm).length})',
                      ),
                      selected: _filterOnly5km,
                      onSelected: (_) => setState(() => _filterOnly5km = true),
                      selectedColor: const Color(0xFF0284C7),
                    ),
                  ],
                ),
              ],
            ),
          ),
          if (_isLoading) const LinearProgressIndicator(),
          Expanded(
            child: visibleSpots.isEmpty
                ? const Center(
                    child: Text(
                      '현재 위치 반경 5km 이내에 등록된 거점이 없습니다.\n[전체 거점]을 눌러 확인해 주세요.',
                      textAlign: TextAlign.center,
                      style: TextStyle(color: Colors.white70),
                    ),
                  )
                : ListView.builder(
                    padding: const EdgeInsets.all(12),
                    itemCount: visibleSpots.length,
                    itemBuilder: (context, index) {
                      final spot = visibleSpots[index];
                      return Card(
                        color: const Color(0xFF1E293B),
                        margin: const EdgeInsets.only(bottom: 10),
                        child: ExpansionTile(
                          title: Text(
                            '${index + 1}. ${spot.name} (${spot.dong})',
                            style: const TextStyle(fontWeight: FontWeight.bold),
                          ),
                          subtitle: Text(
                            '내 위치에서 ${spot.distanceKm.toStringAsFixed(1)}km · 평균 ${spot.baseScore}점 · 숙박 x${spot.lodgingScore}',
                            style: const TextStyle(
                                fontSize: 12, color: Colors.white70),
                          ),
                          trailing: Column(
                            mainAxisAlignment: MainAxisAlignment.center,
                            crossAxisAlignment: CrossAxisAlignment.end,
                            children: [
                              Text(
                                '${spot.finalScore.toStringAsFixed(0)}점',
                                style: const TextStyle(
                                    fontSize: 16,
                                    fontWeight: FontWeight.bold,
                                    color: Color(0xFF38BDF8)),
                              ),
                              const Text('주변동네분석',
                                  style: TextStyle(
                                      fontSize: 10, color: Colors.greenAccent)),
                            ],
                          ),
                          children: [
                            Padding(
                              padding: const EdgeInsets.all(12.0),
                              child: Row(
                                mainAxisAlignment:
                                    MainAxisAlignment.spaceAround,
                                children: [
                                  ElevatedButton.icon(
                                    icon: const Icon(Icons.analytics, size: 18),
                                    label: const Text('인근 동네 점수 비교'),
                                    onPressed: () => _showNearbyAnalysis(spot),
                                  ),
                                  ElevatedButton.icon(
                                    icon: const Icon(Icons.navigation,
                                        size: 18, color: Colors.greenAccent),
                                    label: const Text('네이버 길안내'),
                                    onPressed: () => _openNaverMap(spot),
                                  ),
                                ],
                              ),
                            ),
                          ],
                        ),
                      );
                    },
                  ),
          ),
        ],
      ),
    );
  }
}
