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
  final String gu; // 구 정보 (JSON에 없어도 dong으로 자동 매핑)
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
    required this.gu,
    required this.lat,
    required this.lng,
    required this.lodgingScore,
    required this.hourlyAvg,
  });

  // 기존 JSON에 'gu' 필드가 없어도 동 이름으로 자동 분류
  static String inferGu(String dong, String? rawGu) {
    if (rawGu != null && rawGu.trim().isNotEmpty) return rawGu.trim();
    if (RegExp(r'구월|간석|만수|장수|서창|운연|남촌|도림|논현|고잔|소래').hasMatch(dong)) return '남동구';
    if (RegExp(r'주안|숭의|용현|학익|도화|문학|관교|제물포|인하').hasMatch(dong)) return '미추홀구';
    if (RegExp(r'옥련|선학|연수|청학|동춘|송도').hasMatch(dong)) return '연수구';
    if (RegExp(r'부평|산곡|청천|갈산|삼산|부개|일신|십정|굴포|동암').hasMatch(dong)) return '부평구';
    if (RegExp(r'효성|계산|작전|서운|임학|용종|병방|방축|박촌|귤현|계양').hasMatch(dong)) return '계양구';
    if (RegExp(r'석남|가정|신현|원창|가좌|검암|경서|연희|청라|검단|마전|당하|원당|불로|오류|왕길').hasMatch(dong)) return '서구';
    if (RegExp(r'신포|연안|신흥|도원|율목|동인천|북성|송월|영종|운서|운남|운북|을왕|용유|공항').hasMatch(dong)) return '중구';
    if (RegExp(r'만석|화수|송현|화평|창영|금곡|송림').hasMatch(dong)) return '동구';
    return '기타';
  }

  factory DemandSpot.fromJson(Map<String, dynamic> json) {
    final dong = json['dong'] as String;
    return DemandSpot(
      name: json['name'],
      dong: dong,
      gu: inferGu(dong, json['gu'] as String?),
      lat: (json['lat'] as num).toDouble(),
      lng: (json['lng'] as num).toDouble(),
      lodgingScore: (json['lodging_score'] as num).toDouble(),
      hourlyAvg: json['hourly_avg'] as Map<String, dynamic>,
    );
  }
}

class _NearbySpotInfo {
  final DemandSpot spot;
  final double distFromSelected;

  _NearbySpotInfo({required this.spot, required this.distFromSelected});
}

class _KmaGrid {
  final int nx;
  final int ny;
  const _KmaGrid(this.nx, this.ny);
}

class DemandRadarPage extends StatefulWidget {
  const DemandRadarPage({super.key});

  @override
  State<DemandRadarPage> createState() => _DemandRadarPageState();
}

class _DemandRadarPageState extends State<DemandRadarPage> {
  static const double _distancePenaltyPerKm = 6.0;
  static const double _nearbyFilterRadiusKm = 5.0;
  static const int _minDemandScore = 40; // 저수요 기준 점수

  static const List<String> _guList = [
    '인천전체',
    '남동구',
    '미추홀구',
    '연수구',
    '부평구',
    '계양구',
    '서구',
    '중구',
    '동구',
  ];

  List<DemandSpot> _spots = [];
  String _updatedPeriod = '';
  double _myLat = 37.4562; // 기본: 인천 남동구 만수동
  double _myLng = 126.7261;
  String _currentDong = '만수동'; // 현재 위치 기준 가장 가까운 동
  String _gpsStatus = '기본 위치';
  String _weatherText = '날씨 확인 전 (기본 가중치 1.0)';
  double _weatherWeight = 1.0;
  bool _isLoading = false;

  // 필터 상태
  String _selectedGu = '인천전체';
  bool _filterOnly5km = false;
  bool _hideLowDemand = true; // 기본값: 수요 낮은 동네 숨김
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
        setState(() => _gpsStatus = 'GPS 꺼짐');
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
        _gpsStatus = 'GPS 수신 중';
      });
    } catch (e) {
      setState(() => _gpsStatus = 'GPS 오류');
    }
  }

  // [추가] 기상청 공식 위도·경도 -> 격자 좌표(nx, ny) 자동 변환 함수 (LCC 투영)
  _KmaGrid _convertToKmaGrid(double lat, double lng) {
    const double re = 6371.00877; // 지구 반경(km)
    const double grid = 5.0; // 격자 간격(km)
    const double slat1 = 30.0; // 투영 위도1(degree)
    const double slat2 = 60.0; // 투영 위도2(degree)
    const double olon = 126.0; // 기준점 경도(degree)
    const double olat = 38.0; // 기준점 위도(degree)
    const double xo = 43.0; // 기준점 X좌표(GRID)
    const double yo = 136.0; // 기준점 Y좌표(GRID)

    const double degrad = pi / 180.0;
    final double reGrid = re / grid;
    final double slat1Rad = slat1 * degrad;
    final double slat2Rad = slat2 * degrad;
    final double olonRad = olon * degrad;
    final double olatRad = olat * degrad;

    double sn = tan(pi * 0.25 + slat2Rad * 0.5) / tan(pi * 0.25 + slat1Rad * 0.5);
    sn = log(cos(slat1Rad) / cos(slat2Rad)) / log(sn);
    double sf = tan(pi * 0.25 + slat1Rad * 0.5);
    sf = pow(sf, sn) * cos(slat1Rad) / sn;
    double ro = tan(pi * 0.25 + olatRad * 0.5);
    ro = reGrid * sf / pow(ro, sn);

    double ra = tan(pi * 0.25 + (lat * degrad) * 0.5);
    ra = reGrid * sf / pow(ra, sn);
    double theta = lng * degrad - olonRad;
    if (theta > pi) theta -= 2.0 * pi;
    if (theta < -pi) theta += 2.0 * pi;
    theta *= sn;

    final int nx = (ra * sin(theta) + xo + 0.5).floor();
    final int ny = (ro - ra * cos(theta) + yo + 0.5).floor();
    return _KmaGrid(nx, ny);
  }

  Future<void> _fetchKmaWeather() async {
    try {
      final now = DateTime.now();
      final target =
          now.minute < 40 ? now.subtract(const Duration(hours: 1)) : now;
      final baseDate =
          '${target.year}${target.month.toString().padLeft(2, '0')}${target.day.toString().padLeft(2, '0')}';
      final baseTime = '${target.hour.toString().padLeft(2, '0')}00';

      final grid = _convertToKmaGrid(_myLat, _myLng);
      final encodedKey = _kmaKey.contains('%')
          ? _kmaKey.trim()
          : Uri.encodeComponent(_kmaKey.trim());

      final uri = Uri.parse(
        'https://apis.data.go.kr/1360000/VilageFcstInfoService_2.0/getUltraSrtNcst'
        '?serviceKey=$encodedKey&pageNo=1&numOfRows=20&dataType=JSON'
        '&base_date=$baseDate&base_time=$baseTime&nx=${grid.nx}&ny=${grid.ny}',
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
                '$desc (${t1h.toStringAsFixed(1)}℃) · 격자(${grid.nx},${grid.ny}) · x${w.toStringAsFixed(2)}';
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

    DemandSpot? nearestSpot;
    double minDist = double.infinity;

    for (final s in _spots) {
      final hourMap = s.hourlyAvg[dayKey] as Map<String, dynamic>;
      s.baseScore = _getClosestHourScore(hourMap, now.hour);
      s.distanceKm = _calcDistanceKm(_myLat, _myLng, s.lat, s.lng);
      s.finalScore = (s.baseScore * s.lodgingScore * _weatherWeight) -
          (s.distanceKm * _distancePenaltyPerKm);

      if (s.distanceKm < minDist) {
        minDist = s.distanceKm;
        nearestSpot = s;
      }
    }

    if (nearestSpot != null) {
      _currentDong = nearestSpot.dong;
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
            helperText: '조회 일자와 격자 좌표는 자동 계산됩니다',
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
        title: Text('${selectedSpot.dong} · ${selectedSpot.name}'),
        content: SizedBox(
          width: double.maxFinite,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(
                '기준 거점: ${selectedSpot.dong} (${selectedSpot.name})\n(반경 7km 이내 주요 인접 거점 · 가까운 순)',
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
                              title: Text('${nSpot.dong} · ${nSpot.name}'),
                              subtitle: Text(
                                '${nSpot.gu} · 거점 간 ${info.distFromSelected.toStringAsFixed(1)}km',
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

    // [통합 필터링] 인천전체/구 선택 + 반경 5km + 저수요 숨김
    final visibleSpots = _spots.where((s) {
      if (_selectedGu != '인천전체' && s.gu != _selectedGu) return false;
      if (_filterOnly5km && s.distanceKm > _nearbyFilterRadiusKm) return false;
      if (_hideLowDemand && s.baseScore < _minDemandScore) return false;
      return true;
    }).toList();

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
            padding: const EdgeInsets.fromLTRB(14, 12, 14, 10),
            color: const Color(0xFF1E293B),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  '기준: $_updatedPeriod  |  현재 ${now.hour}시  |  표시 ${visibleSpots.length}곳',
                  style: const TextStyle(fontSize: 12, color: Colors.white70),
                ),
                const SizedBox(height: 4),
                Text(
                  '📍 현재 위치: $_currentDong ($_gpsStatus · ${_myLat.toStringAsFixed(4)}, ${_myLng.toStringAsFixed(4)})',
                  style: const TextStyle(
                      fontSize: 13, fontWeight: FontWeight.w500),
                ),
                const SizedBox(height: 4),
                Text('☁️ $_weatherText',
                    style: const TextStyle(
                        fontSize: 13, color: Color(0xFF38BDF8))),
                const SizedBox(height: 10),
                // 1) 반경 5km + 저수요 동네 숨김 토글
                Wrap(
                  spacing: 8,
                  runSpacing: 6,
                  children: [
                    FilterChip(
                      label: const Text('내 반경 5km 이내'),
                      selected: _filterOnly5km,
                      onSelected: (val) => setState(() => _filterOnly5km = val),
                      selectedColor: const Color(0xFF0284C7),
                    ),
                    FilterChip(
                      label: Text('저수요 숨김 (${_minDemandScore}점 미만)'),
                      selected: _hideLowDemand,
                      onSelected: (val) => setState(() => _hideLowDemand = val),
                      selectedColor: const Color(0xFF0284C7),
                    ),
                  ],
                ),
                const SizedBox(height: 8),
                // 2) 인천전체 / 구별 가로 스크롤 선택
                SizedBox(
                  height: 36,
                  child: ListView.separated(
                    scrollDirection: Axis.horizontal,
                    itemCount: _guList.length,
                    separatorBuilder: (_, __) => const SizedBox(width: 6),
                    itemBuilder: (context, index) {
                      final gu = _guList[index];
                      final isSelected = _selectedGu == gu;
                      return ChoiceChip(
                        label: Text(gu, style: const TextStyle(fontSize: 12)),
                        selected: isSelected,
                        onSelected: (_) => setState(() => _selectedGu = gu),
                        selectedColor: const Color(0xFF0EA5E9),
                        visualDensity: VisualDensity.compact,
                      );
                    },
                  ),
                ),
              ],
            ),
          ),
          if (_isLoading) const LinearProgressIndicator(),
          Expanded(
            child: visibleSpots.isEmpty
                ? const Center(
                    child: Text(
                      '조건에 맞는 거점이 없습니다.\n[저수요 숨김]을 끄거나 [인천전체]를 선택해 주세요.',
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
                            '${index + 1}. ${spot.dong} · ${spot.name}',
                            style: const TextStyle(fontWeight: FontWeight.bold),
                          ),
                          subtitle: Text(
                            '${spot.gu} · 내 위치에서 ${spot.distanceKm.toStringAsFixed(1)}km · 평균 ${spot.baseScore}점 · 숙박 x${spot.lodgingScore}',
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
