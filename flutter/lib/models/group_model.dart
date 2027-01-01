import 'package:flutter/widgets.dart';
import 'package:flutter_hbb/common.dart';
import 'package:flutter_hbb/common/hbbs/hbbs.dart';
import 'package:flutter_hbb/common/widgets/peers_view.dart';
import 'package:flutter_hbb/models/model.dart';
import 'package:flutter_hbb/models/peer_model.dart';
import 'package:flutter_hbb/models/platform_model.dart';
import 'package:get/get.dart';
import 'dart:convert';
import '../utils/http_service.dart' as http;
import 'session_auth.dart';

class GroupApi {
  const GroupApi();

  bool get disabled => bind.isDisableGroupPanel();
  bool get isLogin => gFFI.userModel.isLogin;
  String get networkError => gFFI.userModel.networkError.value;
  String get userName => gFFI.userModel.userName.value;
  String get accessToken => bind.mainGetLocalOption(key: 'access_token');
  Future<String> getApiServer() => bind.mainGetApiServer();

  Future<http.Response> get(Uri uri, String token) {
    return http.get(uri, headers: {'Authorization': 'Bearer $token'});
  }

  Future<void> resetSessionIfCurrent(String token) {
    return gFFI.userModel.resetIfTokenCurrent(token, resetOther: true);
  }

  void notifyLoad() {
    platformFFI.tryHandle({'name': LoadEvent.group});
  }

  void saveCache(String json) {
    bind.mainSaveGroup(json: json);
  }

  Future<String> loadCache() => bind.mainLoadGroup();

  Future<void> clearCache() async {
    await bind.mainClearGroup();
  }

  String translateText(String key) => translate(key);
}

class _GroupAuthFailure implements Exception {
  final SessionRequest request;

  const _GroupAuthFailure(this.request);
}

class _StaleGroupPull implements Exception {
  const _StaleGroupPull();
}

class GroupModel {
  final RxBool groupLoading = false.obs;
  final RxString groupLoadError = "".obs;
  final RxList<DeviceGroupPayload> deviceGroups = RxList.empty(growable: true);
  final RxList<UserPayload> users = RxList.empty(growable: true);
  final RxList<Peer> peers = RxList.empty(growable: true);
  final RxBool isSelectedDeviceGroup = false.obs;
  final RxString selectedAccessibleItemName = ''.obs;
  final RxString searchAccessibleItemNameText = ''.obs;
  WeakReference<FFI> parent;
  final GroupApi _api;
  final SessionRequestGuard _sessionGuard = SessionRequestGuard();
  String? _boundToken;
  SessionRequest? _activePull;
  SessionRequest? _loadingRequest;
  var initialized = false;
  var _cacheLoadOnceFlag = false;

  final Map<String, VoidCallback> _peerIdUpdateListeners = {};

  bool get emtpy => deviceGroups.isEmpty && users.isEmpty && peers.isEmpty;

  late final Peers peersModel;

  GroupModel(this.parent, {GroupApi api = const GroupApi()}) : _api = api {
    peersModel = Peers(
        name: PeersModelName.group,
        getInitPeers: () => peers,
        loadEvent: LoadEvent.group);
  }

  bool _isCurrent(SessionRequest request) =>
      _sessionGuard.isCurrent(request, _api.accessToken);

  void _clearSessionState() {
    _activePull = null;
    _loadingRequest = null;
    groupLoading.value = false;
    initialized = false;
    groupLoadError.value = '';
    deviceGroups.clear();
    users.clear();
    peers.clear();
    selectedAccessibleItemName.value = '';
  }

  void _ensureBoundToken(String token) {
    if (_boundToken == token) return;
    _sessionGuard.invalidate();
    _boundToken = token;
    _clearSessionState();
  }

  void onAuthSessionChanged(String token) {
    _sessionGuard.invalidate();
    _boundToken = token;
    _clearSessionState();
  }

  Future<void> pull({force = true, quiet = false}) async {
    final token = _api.accessToken;
    if (token.isEmpty) {
      _ensureBoundToken('');
      return;
    }
    _ensureBoundToken(token);
    if (_api.disabled) return;
    if (!_api.isLogin) return;
    if (_api.networkError.isNotEmpty) return;
    if (!force && initialized) return;
    final request = _sessionGuard.capture(token);
    if (_activePull != null && _isCurrent(_activePull!)) return;
    _activePull = request;
    final ownsLoading = !quiet;
    if (ownsLoading) {
      _loadingRequest = request;
      groupLoading.value = true;
      groupLoadError.value = "";
    }
    try {
      await _pull(request);
      if (!_isCurrent(request)) return;
      _tryHandlePullError();
    } on _StaleGroupPull {
      return;
    } on _GroupAuthFailure catch (failure) {
      if (_isCurrent(failure.request)) {
        groupLoading.value = false;
        _loadingRequest = null;
        await _api.resetSessionIfCurrent(failure.request.token);
      }
      return;
    } catch (e) {
      if (_isCurrent(request)) {
        print("pull accessibles error: $e");
      }
      return;
    } finally {
      if (identical(_activePull, request)) {
        _activePull = null;
      }
      if (identical(_loadingRequest, request)) {
        _loadingRequest = null;
        groupLoading.value = false;
      }
    }
    if (!_isCurrent(request)) return;
    initialized = true;
    _api.notifyLoad();
    _saveCache(request);
  }

  Future<void> _pull(SessionRequest request) async {
    List<DeviceGroupPayload> tmpDeviceGroups = List.empty(growable: true);
    if (!await _getDeviceGroups(tmpDeviceGroups, request)) {
      // old hbbs doesn't support this api
      // return;
    }
    tmpDeviceGroups.sort((a, b) => a.name.compareTo(b.name));
    List<UserPayload> tmpUsers = List.empty(growable: true);
    if (!await _getUsers(tmpUsers, request)) {
      return;
    }
    List<Peer> tmpPeers = List.empty(growable: true);
    if (!await _getPeers(tmpPeers, request)) {
      return;
    }
    if (!_isCurrent(request)) throw const _StaleGroupPull();
    deviceGroups.value = tmpDeviceGroups;
    // me first
    var index =
        tmpUsers.indexWhere((user) => user.name == _api.userName);
    if (index != -1) {
      var user = tmpUsers.removeAt(index);
      tmpUsers.insert(0, user);
    }
    users.value = tmpUsers;
    if (!users.any((u) => u.name == selectedAccessibleItemName.value) &&
        !deviceGroups.any((d) => d.name == selectedAccessibleItemName.value)) {
      selectedAccessibleItemName.value = '';
    }
    // recover online
    final oldOnlineIDs = peers.where((e) => e.online).map((e) => e.id).toList();
    peers.value = tmpPeers;
    peers
        .where((e) => oldOnlineIDs.contains(e.id))
        .map((e) => e.online = true)
        .toList();
    groupLoadError.value = '';
    _callbackPeerUpdate();
  }

  Future<SessionHttpResult> _get(Uri uri, SessionRequest request) async {
    if (!_isCurrent(request)) throw const _StaleGroupPull();
    final http.Response response;
    try {
      response = await _api.get(uri, request.token);
    } catch (_) {
      if (!_isCurrent(request)) throw const _StaleGroupPull();
      rethrow;
    }
    if (!_isCurrent(request)) throw const _StaleGroupPull();
    final result = SessionHttpResult(
      request: request,
      statusCode: response.statusCode,
      body: decode_http_response(response),
    );
    if (result.action == SessionResponseAction.invalidSession) {
      throw _GroupAuthFailure(request);
    }
    return result;
  }

  Future<bool> _getDeviceGroups(List<DeviceGroupPayload> tmpDeviceGroups,
      SessionRequest request) async {
    final api = "${await _api.getApiServer()}/api/device-group/accessible";
    try {
      var uri0 = Uri.parse(api);
      final pageSize = 100;
      var total = 0;
      int current = 0;
      do {
        current += 1;
        var uri = Uri(
            scheme: uri0.scheme,
            host: uri0.host,
            path: uri0.path,
            port: uri0.port,
            queryParameters: {
              'current': current.toString(),
              'pageSize': pageSize.toString(),
            });
        final result = await _get(uri, request);
        Map<String, dynamic> json =
            _jsonDecodeResp(result.body, result.statusCode);
        if (json.containsKey('error')) {
          throw json['error'];
        }
        if (result.statusCode != 200) {
          throw 'HTTP ${result.statusCode}';
        }
        if (json.containsKey('total')) {
          if (total == 0) total = json['total'];
          if (json.containsKey('data')) {
            final data = json['data'];
            if (data is List) {
              for (final user in data) {
                final u = DeviceGroupPayload.fromJson(user);
                int index = tmpDeviceGroups.indexWhere((e) => e.name == u.name);
                if (index < 0) {
                  tmpDeviceGroups.add(u);
                } else {
                  tmpDeviceGroups[index] = u;
                }
              }
            }
          }
        }
      } while (current * pageSize < total);
      return true;
    } on _GroupAuthFailure {
      rethrow;
    } on _StaleGroupPull {
      rethrow;
    } catch (err) {
      if (_isCurrent(request)) {
        debugPrint('get accessible device groups: $err');
      }
      // old hbbs doesn't support this api
      // groupLoadError.value =
      //     '${translate('pull_group_failed_tip')}: ${translate(err.toString())}';
    }
    return false;
  }

  Future<bool> _getUsers(
      List<UserPayload> tmpUsers, SessionRequest request) async {
    final api = "${await _api.getApiServer()}/api/users";
    try {
      var uri0 = Uri.parse(api);
      final pageSize = 100;
      var total = 0;
      int current = 0;
      do {
        current += 1;
        var uri = Uri(
            scheme: uri0.scheme,
            host: uri0.host,
            path: uri0.path,
            port: uri0.port,
            queryParameters: {
              'current': current.toString(),
              'pageSize': pageSize.toString(),
              'accessible': '',
              'status': '1',
            });
        final result = await _get(uri, request);
        Map<String, dynamic> json =
            _jsonDecodeResp(result.body, result.statusCode);
        if (json.containsKey('error')) {
          if (json['error'] == 'Admin required!' ||
              json['error']
                  .toString()
                  .contains('ambiguous column name: status')) {
            throw _api.translateText(
                'upgrade_rustdesk_server_pro_to_{1.1.10}_tip');
          } else {
            throw json['error'];
          }
        }
        if (result.statusCode != 200) {
          throw 'HTTP ${result.statusCode}';
        }
        if (json.containsKey('total')) {
          if (total == 0) total = json['total'];
          if (json.containsKey('data')) {
            final data = json['data'];
            if (data is List) {
              for (final user in data) {
                final u = UserPayload.fromJson(user);
                int index = tmpUsers.indexWhere((e) => e.name == u.name);
                if (index < 0) {
                  tmpUsers.add(u);
                } else {
                  tmpUsers[index] = u;
                }
              }
            }
          }
        }
      } while (current * pageSize < total);
      return true;
    } on _GroupAuthFailure {
      rethrow;
    } on _StaleGroupPull {
      rethrow;
    } catch (err) {
      if (_isCurrent(request)) {
        debugPrint('get accessible users: $err');
        groupLoadError.value =
            '${_api.translateText('pull_group_failed_tip')}: ${_api.translateText(err.toString())}';
      }
    }
    return false;
  }

  Future<bool> _getPeers(
      List<Peer> tmpPeers, SessionRequest request) async {
    try {
      final api = "${await _api.getApiServer()}/api/peers";
      var uri0 = Uri.parse(api);
      final pageSize = 100;
      var total = 0;
      int current = 0;
      do {
        current += 1;
        var queryParameters = {
          'current': current.toString(),
          'pageSize': pageSize.toString(),
          'accessible': '',
          'status': '1',
        };
        var uri = Uri(
            scheme: uri0.scheme,
            host: uri0.host,
            path: uri0.path,
            port: uri0.port,
            queryParameters: queryParameters);
        final result = await _get(uri, request);
        Map<String, dynamic> json =
            _jsonDecodeResp(result.body, result.statusCode);
        if (json.containsKey('error')) {
          throw json['error'];
        }
        if (result.statusCode != 200) {
          throw 'HTTP ${result.statusCode}';
        }
        if (json.containsKey('total')) {
          if (total == 0) total = json['total'];
          if (json.containsKey('data')) {
            final data = json['data'];
            if (data is List) {
              for (final p in data) {
                final peerPayload = PeerPayload.fromJson(p);
                final peer = PeerPayload.toPeer(peerPayload);
                int index = tmpPeers.indexWhere((e) => e.id == peer.id);
                if (index < 0) {
                  tmpPeers.add(peer);
                } else {
                  tmpPeers[index] = peer;
                }
              }
            }
          }
        }
      } while (current * pageSize < total);
      return true;
    } on _GroupAuthFailure {
      rethrow;
    } on _StaleGroupPull {
      rethrow;
    } catch (err) {
      if (_isCurrent(request)) {
        debugPrint('get accessible peers: $err');
        groupLoadError.value =
            '${_api.translateText('pull_group_failed_tip')}: ${_api.translateText(err.toString())}';
      }
    }
    return false;
  }

  Map<String, dynamic> _jsonDecodeResp(String body, int statusCode) {
    try {
      Map<String, dynamic> json = jsonDecode(body);
      return json;
    } catch (e) {
      final err = body.isNotEmpty && body.length < 128 ? body : e.toString();
      if (statusCode != 200) {
        throw 'HTTP $statusCode, $err';
      }
      throw err;
    }
  }

  void _saveCache(SessionRequest request) {
    if (!_isCurrent(request)) return;
    try {
      final map = (<String, dynamic>{
        "access_token": request.token,
        "device_groups": deviceGroups.map((e) => e.toGroupCacheJson()).toList(),
        "users": users.map((e) => e.toGroupCacheJson()).toList(),
        'peers': peers.map((e) => e.toGroupCacheJson()).toList()
      });
      _api.saveCache(jsonEncode(map));
    } catch (e) {
      debugPrint('group save:$e');
    }
  }

  Future<void> loadCache() async {
    try {
      if (_cacheLoadOnceFlag || groupLoading.value || initialized) return;
      _cacheLoadOnceFlag = true;
      final accessToken = _api.accessToken;
      if (accessToken.isEmpty) return;
      _ensureBoundToken(accessToken);
      final request = _sessionGuard.capture(accessToken);
      final cache = await _api.loadCache();
      if (groupLoading.value || !_isCurrent(request)) return;
      final data = jsonDecode(cache);
      if (data == null || data['access_token'] != accessToken) return;
      if (!_isCurrent(request)) return;
      deviceGroups.clear();
      users.clear();
      peers.clear();
      if (data['device_groups'] is List) {
        for (var u in data['device_groups']) {
          deviceGroups.add(DeviceGroupPayload.fromJson(u));
        }
      }
      if (data['users'] is List) {
        for (var u in data['users']) {
          users.add(UserPayload.fromJson(u));
        }
      }
      if (data['peers'] is List) {
        for (final peer in data['peers']) {
          peers.add(Peer.fromJson(peer));
        }
        _callbackPeerUpdate();
      }
    } catch (e) {
      debugPrint("load group cache: $e");
    }
  }

  reset() async {
    _sessionGuard.invalidate();
    _boundToken = null;
    _clearSessionState();
    await _api.clearCache();
  }

  void _callbackPeerUpdate() {
    for (var listener in _peerIdUpdateListeners.values) {
      listener();
    }
  }

  void addPeerUpdateListener(String key, VoidCallback listener) {
    _peerIdUpdateListeners[key] = listener;
  }

  void removePeerUpdateListener(String key) {
    _peerIdUpdateListeners.remove(key);
  }

  void _tryHandlePullError() {
    String errorMessage = groupLoadError.value;
    // The error message is "Retrieving accessible devices is disabled."
    if (errorMessage.toLowerCase().contains('disabled')) {
      users.clear();
      peers.clear();
      deviceGroups.clear();
    }
  }
}
