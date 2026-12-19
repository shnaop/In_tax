import 'dart:async';
import 'dart:convert';
import 'dart:math';

import 'package:flutter/material.dart';
import 'package:geolocator/geolocator.dart';
import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:url_launcher/url_launcher.dart';

void main() {
  runApp(const IncheonTaxiDemandApp());
}

class IncheonTaxiDemandApp extends StatelessWidget {
  const IncheonTaxiDemandApp({super.key});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: '인천 개인택시 수요 예측',
      debugShowCheckedModeBanner: false,
      theme: ThemeData.dark().copyWith(
        scaffoldBackgroundColor: const Color(0xFF0A0F1A),
        colorScheme: const ColorScheme.dark(
          primary: Color(0xFFFACC15),
          secondary: Color(0xFF38BDF8),
        ),
        cardColor: const Color(0xFF151E2E),
      ),
      home: const DemandHomePage(),
    );
  }
}

class TaxiSpot {
  final String name;
  final String dong;
  final double lat;
  final double lng;
  final int baseScore;
  double distanceKm;
  int demandScore;
  int? apiFullCase;
  int? apiRank;

  TaxiSpot({
    required this.name,
    required this.dong,
    required this.lat,
    required this.lng,
    required this.baseScore,
    this.distanceKm = 0.0,
    this.demandScore = 0,
    this.apiFullCase,
    this.apiRank,
  });
}

class DemandHomePage extends StatefulWidget {
  const DemandHomePage({super.key});

  @override
  State<DemandHomePage> createState() => _DemandHomePageState();
}

class _DemandHomePageState extends State<DemandHomePage> {
  final TextEditingController _apiKeyController = TextEditingController();
  final TextEditingController _ymdController = TextEditingController(text: '20220701');

  double _currentLat = 37.4480;
  double _currentLng = 126.7010;
  String _currentDong = '남동구 구월동 (기본)';
  String _gpsStatus = 'GPS 연결 확인 중...';
  bool _gpsConnected = false;

  bool _isRainOrSnow = false;
  bool _sortByDistance = true;
  bool _isApiLoading = false;
  String _apiStatus = '인증키 입력 후 [API 호출]을 누르세요.';
  String _rawApiPreview = '';

  StreamSubscription<Position>? _positionSubscription;

  final List<TaxiSpot> _spots = [
    TaxiSpot(name: '구월동 로데오거리 입구', dong: '남동구 구월동', lat: 37.4426, lng: 126.7013, baseScore: 92),
    TaxiSpot(name: '인천터미널역 (롯데백화점)', dong: '미추홀구 관교동', lat: 37.4419, lng: 126.6996, baseScore: 89),
    TaxiSpot(name: '주안역 남부광장 승차대', dong: '미추홀구 주안동', lat: 37.4648, lng: 126.6805, baseScore: 90),
    TaxiSpot(name: '부평역 북부광장 승차대', dong: '부평구 부평동', lat: 37.4895, lng: 126.7245, baseScore: 94),
    TaxiSpot(name: '송도 센트럴파크역', dong: '연수구 송도동', lat: 37.3930, lng: 126.6347, baseScore: 84),
    TaxiSpot(name: '계양역 공항철도 승차대', dong: '계양구 귤현동', lat: 37.5715, lng: 126.7361, baseScore: 82),
    TaxiSpot(name: '인천시청역 5번 출구', dong: '남동구 구월동', lat: 37.4573, lng: 126.7024, baseScore: 78),
    TaxiSpot(name: '모래내시장역 2번 출구', dong: '남동구 구월동', lat: 37.4557, lng: 126.7204, baseScore: 76),
    TaxiSpot(name: '만수역 사거리', dong: '남동구 만수동', lat: 37.4547, lng: 126.7322, baseScore: 74),
    TaxiSpot(name: '인천공항 T1 여객터미널', dong: '중구 운서동', lat: 37.4494, lng: 126.4508, baseScore: 95),
    TaxiSpot(name: '인천공항 T2 여객터미널', dong: '중구 운서동', lat: 37.4682, lng: 126.4337, baseScore: 93),
    TaxiSpot(name: '청라국제도시역', dong: '서구 청라동', lat: 37.5562, lng: 126.6258, baseScore: 80),
  ];

  @override
  void initState() {
    super.initState();
    _loadSavedPrefs();
    _recalculateSpots();
    _startGpsTracking();
  }

  @override
  void dispose() {
    _positionSubscription?.cancel();
    _apiKeyController.dispose();
    _ymdController.dispose();
    super.dispose();
  }

  Future<void> _loadSavedPrefs() async {
    final prefs = await SharedPreferences.getInstance();
    final savedKey = prefs.getString('ictaxi_api_key') ?? '';
    final savedYmd = prefs.getString('ictaxi_ymd') ?? '20220701';
    if (savedKey.isNotEmpty) {
      _apiKeyController.text = savedKey;
      setState(() {
        _apiStatus = '저장된 인증키 로드 완료';
      });
    }
    _ymdController.text = savedYmd;
  }

  Future<void> _saveApiKey() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString('ictaxi_api_key', _apiKeyController.text.trim());
    await prefs.setString('ictaxi_ymd', _ymdController.text.trim());
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      const SnackBar(content: Text('인증키와 조회일자가 기기에 저장되었습니다.')),
    );
  }

  Future<void> _startGpsTracking() async {
    try {
      bool serviceEnabled = await Geolocator.isLocationServiceEnabled();
      if (!serviceEnabled) {
        setState(() {
          _gpsConnected = false;
          _gpsStatus = 'GPS 꺼짐 (기기 위치 설정을 켜주세요)';
        });
        return;
      }

      LocationPermission permission = await Geolocator.checkPermission();
      if (permission == LocationPermission.denied) {
        permission = await Geolocator.requestPermission();
        if (permission == LocationPermission.denied) {
          setState(() {
            _gpsConnected = false;
            _gpsStatus = '위치 권한 거부됨 (기본 위치로 표시 중)';
          });
          return;
        }
      }

      if (permission == LocationPermission.deniedForever) {
        setState(() {
          _gpsConnected = false;
          _gpsStatus = '위치 권한 영구 거부 (설정에서 허용 필요)';
        });
        return;
      }

      final currentPos = await Geolocator.getCurrentPosition(
        locationSettings: const LocationSettings(accuracy: LocationAccuracy.high),
      );
      _updatePosition(currentPos);

      _positionSubscription?.cancel();
      _positionSubscription = Geolocator.getPositionStream(
        locationSettings: const LocationSettings(
          accuracy: LocationAccuracy.high,
          distanceFilter: 20,
        ),
      ).listen((Position pos) {
        _updatePosition(pos);
      });
    } catch (e) {
      setState(() {
        _gpsConnected = false;
        _gpsStatus = 'GPS 수신 지연 (기본 위치 유지 중)';
      });
    }
  }

  void _updatePosition(Position pos) {
    setState(() {
      _currentLat = pos.latitude;
      _currentLng = pos.longitude;
      _gpsConnected = true;
      _gpsStatus = '실시간 GPS 연결됨 (±${pos.accuracy.toStringAsFixed(0)}m)';
      _currentDong = _findNearestDong(_currentLat, _currentLng);
      _recalculateSpots();
    });
  }

  String _findNearestDong(double lat, double lng) {
    double minDist = double.infinity;
    String bestDong = '인천광역시';
    for (final s in _spots) {
      final d = _haversineKm(lat, lng, s.lat, s.lng);
      if (d < minDist) {
        minDist = d;
        bestDong = s.dong;
      }
    }
    return bestDong;
  }

  double _haversineKm(double lat1, double lon1, double lat2, double lon2) {
    const r = 6371.0;
    final dLat = (lat2 - lat1) * pi / 180.0;
    final dLon = (lon2 - lon1) * pi / 180.0;
    final a = sin(dLat / 2) * sin(dLat / 2) +
        cos(lat1 * pi / 180.0) *
            cos(lat2 * pi / 180.0) *
            sin(dLon / 2) *
            sin(dLon / 2);
    final c = 2 * atan2(sqrt(a), sqrt(1 - a));
    return r * c;
  }

  void _recalculateSpots() {
    final hour = DateTime.now().hour;
    final weatherBonus = _isRainOrSnow ? 15 : 0;
    final nightBonus = (hour >= 22 || hour <= 2) ? 10 : 0;

    for (final spot in _spots) {
      spot.distanceKm = _haversineKm(_currentLat, _currentLng, spot.lat, spot.lng);
      final apiBonus = (spot.apiFullCase != null) ? (spot.apiFullCase! / 10).clamp(0, 15).round() : 0;
      final rawScore = spot.baseScore + weatherBonus + nightBonus + apiBonus - (spot.distanceKm * 1.2);
      spot.demandScore = rawScore.clamp(10, 99).round();
    }

    if (_sortByDistance) {
      _spots.sort((a, b) => a.distanceKm.compareTo(b.distanceKm));
    } else {
      _spots.sort((a, b) => b.demandScore.compareTo(a.demandScore));
    }
  }

  String _normalizeDong(String raw) {
    // 예: "남동구 구월3동" -> "구월" 비교용 정규화
    return raw.replaceAll(RegExp(r'[0-9동구시군읍면 ]'), '');
  }

  Future<void> _fetchIncheonTaxiApi() async {
    final key = _apiKeyController.text.trim();
    final ymd = _ymdController.text.trim().isEmpty ? '20220701' : _ymdController.text.trim();
    if (key.isEmpty) {
      setState(() {
        _apiStatus = '먼저 공공데이터 인증키를 입력해 주세요.';
      });
      return;
    }

    setState(() {
      _isApiLoading = true;
      _apiStatus = '인천시 택시 승차 집중지역 TOP50 호출 중...';
    });

    try {
      final encodedKey = key.contains('%') ? key : Uri.encodeComponent(key);
      final url = Uri.parse(
        'https://apis.data.go.kr/6280000/ICTaxiStat/TaxiIntensiveAreaInfo'
        '?serviceKey=$encodedKey&pageNo=1&numOfRows=50&YMD=$ymd',
      );

      final response = await http.get(url).timeout(const Duration(seconds: 12));
      final body = utf8.decode(response.bodyBytes);

      if (response.statusCode == 200) {
        final decoded = jsonDecode(body);
        final header = decoded['response']?['header'];
        final resultCode = header?['resultCode']?.toString() ?? '';
        final resultMsg = header?['resultMsg']?.toString() ?? '';
        final itemsRaw = decoded['response']?['body']?['items'];

        if (resultCode == '00' && itemsRaw is List) {
          // 기존 API 매칭값 초기화
          for (final spot in _spots) {
            spot.apiFullCase = null;
            spot.apiRank = null;
          }

          int matchedCount = 0;
          for (final item in itemsRaw) {
            final dongName = item['dongName']?.toString() ?? '';
            final fullCase = int.tryParse(item['fullCase']?.toString() ?? '') ?? 0;
            final rank = int.tryParse(item['rank']?.toString() ?? '');
            final normApiDong = _normalizeDong(dongName);

            for (final spot in _spots) {
              final normSpotDong = _normalizeDong(spot.dong);
              if (normApiDong.isNotEmpty &&
                  (normSpotDong.contains(normApiDong) || normApiDong.contains(normSpotDong))) {
                if (spot.apiFullCase == null || fullCase > spot.apiFullCase!) {
                  spot.apiFullCase = fullCase;
                  spot.apiRank = rank;
                  matchedCount++;
                }
              }
            }
          }

          setState(() {
            _recalculateSpots();
            _apiStatus = '연결 성공! (${itemsRaw.length}건 수신 · $matchedCount개 지점 반영)';
            _rawApiPreview = body.length > 400 ? '${body.substring(0, 400)}...' : body;
          });
        } else {
          setState(() {
            _apiStatus = '응답 코드 $resultCode ($resultMsg)';
            _rawApiPreview = body.length > 400 ? '${body.substring(0, 400)}...' : body;
          });
        }
      } else {
        setState(() {
          _apiStatus = '응답 오류 (HTTP ${response.statusCode}) - 키/URL 확인 필요';
          _rawApiPreview = body.length > 400 ? '${body.substring(0, 400)}...' : body;
        });
      }
    } catch (e) {
      setState(() {
        _apiStatus = '연결 실패: $e';
      });
    } finally {
      setState(() {
        _isApiLoading = false;
      });
    }
  }

  Future<void> _openNaverMap(TaxiSpot spot) async {
    final encodedName = Uri.encodeComponent(spot.name);
    final uri = Uri.parse(
      'nmap://route/car?dlat=${spot.lat}&dlng=${spot.lng}&dname=$encodedName&appname=com.incheon.taxi',
    );
    final fallback = Uri.parse(
      'https://map.naver.com/v5/directions/-/-/${spot.lng},${spot.lat},$encodedName/-/car',
    );
    if (!await launchUrl(uri, mode: LaunchMode.externalApplication)) {
      await launchUrl(fallback, mode: LaunchMode.externalApplication);
    }
  }

  Future<void> _openKakaoMap(TaxiSpot spot) async {
    final encodedName = Uri.encodeComponent(spot.name);
    final uri = Uri.parse(
      'kakaomap://route?ep=${spot.lat},${spot.lng}&by=CAR',
    );
    final fallback = Uri.parse(
      'https://map.kakao.com/link/to/$encodedName,${spot.lat},${spot.lng}',
    );
    if (!await launchUrl(uri, mode: LaunchMode.externalApplication)) {
      await launchUrl(fallback, mode: LaunchMode.externalApplication);
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        backgroundColor: const Color(0xFF0F172A),
        title: const Text(
          '인천 개인택시 수요 예측',
          style: TextStyle(fontWeight: FontWeight.bold, fontSize: 19),
        ),
        actions: [
          IconButton(
            icon: const Icon(Icons.my_location, color: Color(0xFFFACC15)),
            tooltip: 'GPS 다시 연결',
            onPressed: _startGpsTracking,
          ),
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
                Row(
                  children: [
                    Icon(
                      _gpsConnected ? Icons.gps_fixed : Icons.gps_not_fixed,
                      color: _gpsConnected ? Colors.greenAccent : Colors.orangeAccent,
                      size: 18,
                    ),
                    const SizedBox(width: 6),
                    Expanded(
                      child: Text(
                        _gpsStatus,
                        style: TextStyle(
                          fontSize: 13,
                          color: _gpsConnected ? Colors.greenAccent : Colors.orangeAccent,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 6),
                Text(
                  '현 위치: $_currentDong',
                  style: const TextStyle(
                    fontSize: 22,
                    fontWeight: FontWeight.bold,
                    color: Colors.white,
                  ),
                ),
              ],
            ),
          ),
          ExpansionTile(
            tilePadding: const EdgeInsets.symmetric(horizontal: 14),
            title: Text(
              '공공데이터 API 설정 ($_apiStatus)',
              style: const TextStyle(fontSize: 13, color: Color(0xFF94A3B8)),
            ),
            children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(14, 0, 14, 12),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    TextField(
                      controller: _apiKeyController,
                      style: const TextStyle(fontSize: 13),
                      decoration: const InputDecoration(
                        hintText: 'ICTaxiStat 인증키 (Encoding/Decoding)',
                        isDense: true,
                        border: OutlineInputBorder(),
                      ),
                    ),
                    const SizedBox(height: 8),
                    TextField(
                      controller: _ymdController,
                      keyboardType: TextInputType.number,
                      style: const TextStyle(fontSize: 13),
                      decoration: const InputDecoration(
                        labelText: '조회일자 (YMD, 예: 20220701)',
                        isDense: true,
                        border: OutlineInputBorder(),
                      ),
                    ),
                    const SizedBox(height: 8),
                    Row(
                      children: [
                        Expanded(
                          child: ElevatedButton(
                            onPressed: _saveApiKey,
                            child: const Text('설정 저장'),
                          ),
                        ),
                        const SizedBox(width: 8),
                        Expanded(
                          child: ElevatedButton(
                            style: ElevatedButton.styleFrom(
                              backgroundColor: const Color(0xFFFACC15),
                              foregroundColor: Colors.black,
                            ),
                            onPressed: _isApiLoading ? null : _fetchIncheonTaxiApi,
                            child: Text(_isApiLoading ? '호출 중...' : 'API 호출 테스트'),
                          ),
                        ),
                      ],
                    ),
                    if (_rawApiPreview.isNotEmpty) ...[
                      const SizedBox(height: 8),
                      Container(
                        padding: const EdgeInsets.all(8),
                        decoration: BoxDecoration(
                          color: Colors.black54,
                          borderRadius: BorderRadius.circular(6),
                        ),
                        child: Text(
                          _rawApiPreview,
                          style: const TextStyle(fontSize: 11, fontFamily: 'monospace'),
                        ),
                      ),
                    ],
                  ],
                ),
              ),
            ],
          ),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
            child: Row(
              children: [
                ChoiceChip(
                  label: const Text('거리순'),
                  selected: _sortByDistance,
                  selectedColor: const Color(0xFFFACC15),
                  labelStyle: TextStyle(
                    color: _sortByDistance ? Colors.black : Colors.white,
                    fontWeight: FontWeight.bold,
                  ),
                  onSelected: (v) {
                    setState(() {
                      _sortByDistance = true;
                      _recalculateSpots();
                    });
                  },
                ),
                const SizedBox(width: 8),
                ChoiceChip(
                  label: const Text('수요점수순'),
                  selected: !_sortByDistance,
                  selectedColor: const Color(0xFFFACC15),
                  labelStyle: TextStyle(
                    color: !_sortByDistance ? Colors.black : Colors.white,
                    fontWeight: FontWeight.bold,
                  ),
                  onSelected: (v) {
                    setState(() {
                      _sortByDistance = false;
                      _recalculateSpots();
                    });
                  },
                ),
                const Spacer(),
                FilterChip(
                  label: const Text('비·눈 가점'),
                  selected: _isRainOrSnow,
                  selectedColor: Colors.lightBlueAccent,
                  labelStyle: TextStyle(
                    color: _isRainOrSnow ? Colors.black : Colors.white,
                    fontWeight: FontWeight.bold,
                  ),
                  onSelected: (val) {
                    setState(() {
                      _isRainOrSnow = val;
                      _recalculateSpots();
                    });
                  },
                ),
              ],
            ),
          ),
          Expanded(
            child: ListView.builder(
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 4),
              itemCount: _spots.length,
              itemBuilder: (context, index) {
                final spot = _spots[index];
                final apiText = spot.apiFullCase != null
                    ? '  ·  실차 ${spot.apiFullCase}건${spot.apiRank != null ? "(${spot.apiRank}위)" : ""}'
                    : '';
                return Card(
                  margin: const EdgeInsets.only(bottom: 10),
                  shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
                  child: Padding(
                    padding: const EdgeInsets.all(14),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Row(
                          children: [
                            Container(
                              padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                              decoration: BoxDecoration(
                                color: index < 3 ? const Color(0xFFFACC15) : Colors.blueGrey,
                                borderRadius: BorderRadius.circular(6),
                              ),
                              child: Text(
                                '${index + 1}위',
                                style: TextStyle(
                                  color: index < 3 ? Colors.black : Colors.white,
                                  fontWeight: FontWeight.bold,
                                  fontSize: 13,
                                ),
                              ),
                            ),
                            const SizedBox(width: 10),
                            Expanded(
                              child: Text(
                                spot.name,
                                style: const TextStyle(
                                  fontSize: 17,
                                  fontWeight: FontWeight.bold,
                                  color: Colors.white,
                                ),
                              ),
                            ),
                          ],
                        ),
                        const SizedBox(height: 6),
                        Text(
                          '${spot.dong}  ·  ${spot.distanceKm.toStringAsFixed(1)}km  ·  수요 ${spot.demandScore}점$apiText',
                          style: const TextStyle(fontSize: 14, color: Color(0xFF94A3B8)),
                        ),
                        const SizedBox(height: 10),
                        Row(
                          children: [
                            Expanded(
                              child: ElevatedButton.icon(
                                style: ElevatedButton.styleFrom(
                                  backgroundColor: const Color(0xFF03C75A),
                                  foregroundColor: Colors.white,
                                  padding: const EdgeInsets.symmetric(vertical: 10),
                                ),
                                onPressed: () => _openNaverMap(spot),
                                icon: const Icon(Icons.navigation, size: 18),
                                label: const Text('네이버 지도', style: TextStyle(fontWeight: FontWeight.bold)),
                              ),
                            ),
                            const SizedBox(width: 8),
                            Expanded(
                              child: ElevatedButton.icon(
                                style: ElevatedButton.styleFrom(
                                  backgroundColor: const Color(0xFFFEE500),
                                  foregroundColor: Colors.black,
                                  padding: const EdgeInsets.symmetric(vertical: 10),
                                ),
                                onPressed: () => _openKakaoMap(spot),
                                icon: const Icon(Icons.directions_car, size: 18),
                                label: const Text('카카오내비', style: TextStyle(fontWeight: FontWeight.bold)),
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
          ),
        ],
      ),
    );
  }
}
