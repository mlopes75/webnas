import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:flutter/foundation.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart';
import 'package:mqtt_client/mqtt_client.dart';
import 'package:mqtt_client/mqtt_server_client.dart';

import 'browser_fs_interop.dart';
import 'crypto_p2p_service.dart';

class WebNasP2pService extends ChangeNotifier {
  static const int _chunkSize = 16 * 1024;
  static const int maxTentativasPin = 3;

    static const List<(String, int)> _brokers = [
    ('wss://broker.emqx.io/mqtt', 8084),
    ('wss://https://hivemq.com/', 8884),
    ('wss://test.mosquitto.org', 8081),
  ];


  final String roomId;
  final String sessionKey;
  final String _clientSenderId =
      'host_${Random.secure().nextInt(99999999).toRadixString(16)}';

  MqttServerClient? _mqtt;
  RTCPeerConnection? _peer;
  RTCDataChannel? _channel;
  CryptoP2pService? _crypto;
  Directory? _rootDir;

  Timer? _mqttTimer;
  Timer? _negTimer;
  Timer? _disconnTimer;

  bool _encerrado = false;
  bool _disposed = false;

  int _peerGen = 0;
  String? _remotoSender;
  bool _remoteDescSet = false;
  bool _sinalLocalEnviado = false;
  final List<Map<String, dynamic>> _iceEntrada = [];
  final List<Map<String, dynamic>> _iceSaida = [];

  Future<void> _filaSinalRx = Future.value();
  Future<void> _filaSinalTx = Future.value();
  Future<void> _filaRx = Future.value();

  String status = 'A iniciar...';
  bool conectado = false;
  bool bloqueadoPorSeguranca = false;
  int tentativasFalhadas = 0;
  double transferenciaProgresso = 0.0;
  String? ficheiroEmTransferencia;

  final List<Uint8List> _rxChunks = [];
  String? _rxFileName;
  int _rxExpectedSize = 0;
  int _rxReceivedSize = 0;
  List<String> _rxTargetPath = <String>[];
  String? _rxId;
  bool _rxSilent = false;

  WebNasP2pService({
    required this.roomId,
    required this.sessionKey,
  });

  String get _topicSignal => 'webnas/v2/signal/$roomId';

  @override
  void notifyListeners() {
    if (!_disposed) super.notifyListeners();
  }

  Future<void> iniciarHost(Directory dir, String pin) async {
    _encerrado = false;
    _rootDir = dir;
    bloqueadoPorSeguranca = false;
    tentativasFalhadas = 0;
    _crypto = await CryptoP2pService.fromCredentials(
      sessionKey: sessionKey,
      pin: pin,
      roomId: roomId,
    );

    final ok = await _ligarMqtt();
    if (!ok) {
      _agendarReligacaoMqtt();
      return;
    }
    _setStatus('Host Linux Ativo — A aguardar telemóvel...', online: false);
  }

  Future<bool> _ligarMqtt() async {
    if (_encerrado) return false;

    final antigo = _mqtt;
    if (antigo != null) {
      antigo.onDisconnected = null;
      try {
        antigo.disconnect();
      } catch (_) {}
      _mqtt = null;
    }

    for (final (url, porta) in _brokers) {
      if (_encerrado) return false;
      try {
        _setStatusSemMudarConexao('A ligar à sinalização...');
        final client = MqttServerClient.withPort(
          url,
          'webnas_linux_$_clientSenderId',
          porta,
        );
        client.useWebSocket = true;
        client.websocketProtocols = MqttClientConstants.protocolsSingleDefault;
        client.setProtocolV311();
        client.keepAlivePeriod = 20;
        client.connectTimeoutPeriod = 5000;
        client.logging(on: false);
        client.onBadCertificate = (_) => true;

        client.connectionMessage = MqttConnectMessage()
            .withClientIdentifier(client.clientIdentifier)
            .startClean();

        await client.connect();
        if (client.connectionStatus?.state != MqttConnectionState.connected) {
          continue;
        }

        _mqtt = client;
        client.onDisconnected = () {
          if (_encerrado) return;
          if (_peer == null) {
            _setStatus('Sinalização perdida — a religar...', online: false);
          }
          _agendarReligacaoMqtt();
        };
        client.subscribe(_topicSignal, MqttQos.atLeastOnce);

        client.updates!.listen(
              (List<MqttReceivedMessage<MqttMessage?>> events) {
            for (final event in events) {
              final rec = event.payload as MqttPublishMessage;
              final raw = MqttPublishPayload.bytesToStringAsString(
                rec.payload.message,
              );
              _filaSinalRx = _filaSinalRx
                  .then((_) => _processarSinalRecebido(raw))
                  .catchError((Object e) => debugPrint('[Sinal] erro: $e'));
            }
          },
        );
        return true;
      } catch (e) {
        debugPrint('[MQTT] Falha em $url:$porta ($e)');
      }
    }

    _setStatus('Erro de rede: sem acesso aos brokers MQTT', online: false);
    return false;
  }

  void _agendarReligacaoMqtt() {
    if (_encerrado || (_mqttTimer?.isActive ?? false)) return;
    _mqttTimer = Timer(const Duration(seconds: 4), () async {
      if (_encerrado) return;
      final ok = await _ligarMqtt();
      if (!ok) {
        _agendarReligacaoMqtt();
      } else if (_peer == null) {
        _setStatus('Host Linux Ativo — A aguardar telemóvel...', online: false);
      }
    });
  }

  Future<void> _enviarSinal(Map<String, dynamic> payload) {
    _filaSinalTx = _filaSinalTx.then((_) async {
      final mqtt = _mqtt;
      if (mqtt == null || _crypto == null || bloqueadoPorSeguranca) return;
      payload['sender'] = _clientSenderId;
      final cifrado = await _crypto!.cifrarTexto(json.encode(payload));
      final builder = MqttClientPayloadBuilder()..addString(cifrado);
      mqtt.publishMessage(_topicSignal, MqttQos.atLeastOnce, builder.payload!);
    }).catchError((Object e) => debugPrint('[Sinal TX] $e'));
    return _filaSinalTx;
  }
  Future<void> _processarSinalRecebido(String cifrado) async {
    if (bloqueadoPorSeguranca || _crypto == null || _encerrado) return;

    Map<String, dynamic> data;
    try {
      final claro = await _crypto!.decifrarTexto(cifrado);
      data = json.decode(claro) as Map<String, dynamic>;
    } catch (_) {
      tentativasFalhadas++;
      if (tentativasFalhadas >= maxTentativasPin) {
        bloqueadoPorSeguranca = true;
        _setStatus('BLOQUEADO: 3 tentativas com PIN errado!', online: false);
        encerrarSessao(manterEstadoBloqueio: true);
      } else {
        notifyListeners();
      }
      return;
    }

    final sender = data['sender'] as String?;
    if (sender == null || sender == _clientSenderId) return;
    final to = data['to'] as String?;
    if (to != null && to != _clientSenderId) return;

    try {
      switch (data['type']) {
        case 'join':
          if (_peer != null) {
            if (sender == _remotoSender) return;
            _descartarPeer();
          }
          tentativasFalhadas = 0;
          _remotoSender = sender;
          await _criarPeer();
        case 'answer':
          if (_peer == null || sender != _remotoSender || _remoteDescSet) return;
          await _peer!.setRemoteDescription(
            RTCSessionDescription(data['sdp'] as String, data['sdpType'] as String),
          );
          _remoteDescSet = true;
          final pendentes = List<Map<String, dynamic>>.from(_iceEntrada);
          _iceEntrada.clear();
          for (final c in pendentes) {
            await _adicionarIce(c);
          }
        case 'ice':
          if (_peer == null || sender != _remotoSender) return;
          if (_remoteDescSet) {
            await _adicionarIce(data);
          } else {
            _iceEntrada.add(data);
          }
      }
    } catch (e) {
      debugPrint('Erro sinal P2P: $e');
    }
  }

  Future<void> _adicionarIce(Map<String, dynamic> data) async {
    try {
      await _peer?.addCandidate(
        RTCIceCandidate(
          data['candidate'] as String,
          data['sdpMid'] as String?,
          (data['sdpMLineIndex'] as num?)?.toInt(),
        ),
      );
    } catch (_) {}
  }

  Future<void> _criarPeer() async {
    if (_peer != null) return;
    final gen = ++_peerGen;
    _remoteDescSet = false;
    _sinalLocalEnviado = false;
    _iceEntrada.clear();
    _iceSaida.clear();

    const stunHost = 'https://google.com';
    const turnHost = 'global.relay.metered.ca';
    final peer = await createPeerConnection({
      'iceServers': [
        {'urls': 'stun:$stunHost:19302'},
        {
          'urls': 'turn:$turnHost:80',
          'username': 'e8dd65b92f62d3e365b807c9',
          'credential': 'uWdWNmkhvyqTWKj/',
        },
        {
          'urls': 'turn:$turnHost:443?transport=tcp',
          'username': 'e8dd65b92f62d3e365b807c9',
          'credential': 'uWdWNmkhvyqTWKj/',
        },
      ],
    });
    _peer = peer;

    peer.onIceCandidate = (RTCIceCandidate c) {
      if (gen != _peerGen || c.candidate == null) return;
      final msg = <String, dynamic>{
        'type': 'ice',
        'to': _remotoSender,
        'candidate': c.candidate,
        'sdpMid': c.sdpMid,
        'sdpMLineIndex': c.sdpMLineIndex,
      };
      if (_sinalLocalEnviado) {
        _enviarSinal(msg);
      } else {
        _iceSaida.add(msg);
      }
    };

    peer.onConnectionState = (RTCPeerConnectionState st) {
      if (gen != _peerGen) return;
      if (st == RTCPeerConnectionState.RTCPeerConnectionStateConnected) {
        _negTimer?.cancel();
        _disconnTimer?.cancel();
        _setStatus('Conectado P2P (2FA + AES-256)', online: true);
      } else if (st == RTCPeerConnectionState.RTCPeerConnectionStateFailed ||
          st == RTCPeerConnectionState.RTCPeerConnectionStateClosed) {
        _aoPerderLigacao(gen);
      } else if (st == RTCPeerConnectionState.RTCPeerConnectionStateDisconnected) {
        _disconnTimer?.cancel();
        _disconnTimer = Timer(const Duration(seconds: 5), () {
          if (gen == _peerGen && !conectado) _aoPerderLigacao(gen);
        });
      }
    };

    _negTimer?.cancel();
    _negTimer = Timer(const Duration(seconds: 25), () {
      if (gen == _peerGen && !conectado) _aoPerderLigacao(gen);
    });

    final ch = await peer.createDataChannel(
      'nas-channel',
      RTCDataChannelInit()..ordered = true,
    );
    _configurarCanal(ch, gen);

    final offer = await peer.createOffer();
    await peer.setLocalDescription(offer);
    await _enviarSinal({
      'type': 'offer',
      'to': _remotoSender,
      'sdp': offer.sdp,
      'sdpType': offer.type,
    });

    _sinalLocalEnviado = true;
    final pendentes = List<Map<String, dynamic>>.from(_iceSaida);
    _iceSaida.clear();
    for (final c in pendentes) {
      await _enviarSinal(c);
    }
  }

  void _descartarPeer() {
    _peerGen++;
    _negTimer?.cancel();
    _disconnTimer?.cancel();
    final ch = _channel;
    final p = _peer;
    _channel = null;
    _peer = null;
    _remotoSender = null;
    _remoteDescSet = false;
    _sinalLocalEnviado = false;
    _iceEntrada.clear();
    _iceSaida.clear();
    _rxChunks.clear();
    _rxFileName = null;
    try {
      ch?.close();
    } catch (_) {}
    try {
      p?.close();
    } catch (_) {}
    ficheiroEmTransferencia = null;
    transferenciaProgresso = 0.0;
  }

  void _aoPerderLigacao(int gen) {
    if (gen != _peerGen || _encerrado) return;
    _descartarPeer();
    if (!bloqueadoPorSeguranca) {
      _setStatus('Cliente desligado — A aguardar nova ligação...', online: false);
    }
  }

  void _configurarCanal(RTCDataChannel ch, int gen) {
    _channel = ch;
    ch.onDataChannelState = (RTCDataChannelState st) {
      if (gen != _peerGen) return;
      if (st == RTCDataChannelState.RTCDataChannelOpen) {
        _negTimer?.cancel();
        _setStatus('Disco Linux Ativo (2FA + AES-256)', online: true);
      } else if (st == RTCDataChannelState.RTCDataChannelClosed) {
        _aoPerderLigacao(gen);
      }
    };

    ch.onMessage = (RTCDataChannelMessage msg) {
      if (gen != _peerGen) return;
      _filaRx = _filaRx
          .then((_) => _tratarMensagem(msg))
          .catchError((Object e) => debugPrint('[RX] erro: $e'));
    };
  }

  Future<void> _tratarMensagem(RTCDataChannelMessage message) async {
    if (message.isBinary) {
      await _receberBlocoBinario(message.binary);
      return;
    }

    final msg = json.decode(message.text) as Map<String, dynamic>;
    final cmd = msg['cmd'] as String?;

    if (cmd == 'bye') {
      _aoPerderLigacao(_peerGen);
      return;
    }

    final path = List<String>.from(msg['path'] ?? const <String>[]);
    if (!path.every(_nomeSeguro)) {
      _enviarJson({'cmd': 'erro', 'msg': 'Caminho inválido'});
      return;
    }

    try {
      switch (cmd) {
        case 'list':
          await _enviarLista(path);
        case 'get_file':
          final nome = msg['nome'] as String;
          if (!_nomeSeguro(nome)) throw Exception('Nome inválido');
          final (bytes, mime) =
          await BrowserFsInterop.lerFicheiro(_rootDir!, path, nome);
          await _enviarBytesEmBlocos(
            nome: nome,
            bytes: bytes,
            mime: mime,
            action: (msg['action'] ?? 'download') as String,
            path: path,
          );
        case 'upload_start':
          final nome = msg['nome'] as String;
          if (!_nomeSeguro(nome)) throw Exception('Nome inválido');
          _rxChunks.clear();
          _rxFileName = nome;
          _rxExpectedSize = (msg['size'] as num).toInt();
          _rxReceivedSize = 0;
          _rxTargetPath = List<String>.from(path);
          _rxId = msg['id'] as String?;
          _rxSilent = msg['silent'] == true;
          ficheiroEmTransferencia = nome;
          transferenciaProgresso = 0.01;
          notifyListeners();
          if (_rxExpectedSize == 0) await _finalizarRececao();
        case 'mkdir':
          final nome = msg['nome'] as String;
          if (!_nomeSeguro(nome)) throw Exception('Nome inválido');
          await BrowserFsInterop.criarPasta(_rootDir!, path, nome);
          await _enviarLista(path);
        case 'delete':
          final nome = msg['nome'] as String;
          if (!_nomeSeguro(nome)) throw Exception('Nome inválido');
          await BrowserFsInterop.eliminarItem(_rootDir!, path, nome);
          await _enviarLista(path);
      }
    } catch (e) {
      _enviarJson({'cmd': 'erro', 'msg': '$e'});
    }
  }

  bool _nomeSeguro(String n) =>
      n.isNotEmpty &&
          n != '.' &&
          n != '..' &&
          !n.contains('/') &&
          !n.contains('\\');

  Future<void> _enviarLista(List<String> path) async {
    final itens = await BrowserFsInterop.listarItens(_rootDir!, path);
    _enviarJson({
      'cmd': 'list_res',
      'path': path,
      'itens': itens.map((e) => e.toMap()).toList(),
    });
  }

  void _enviarJson(Map<String, dynamic> map) {
    final ch = _channel;
    if (ch != null && ch.state == RTCDataChannelState.RTCDataChannelOpen) {
      ch.send(RTCDataChannelMessage(json.encode(map)));
    }
  }

  Future<void> _enviarBytesEmBlocos({
    required String nome,
    required Uint8List bytes,
    required String mime,
    required String action,
    required List<String> path,
  }) async {
    final ch = _channel;
    if (ch == null || _crypto == null) return;

    ficheiroEmTransferencia = nome;
    transferenciaProgresso = 0.01;
    notifyListeners();

    _enviarJson({
      'cmd': 'file_start',
      'nome': nome,
      'mime': mime,
      'size': bytes.length,
      'action': action,
      'path': path,
    });

    int offset = 0;
    int n = 0;
    while (offset < bytes.length) {
      if (_channel != ch || ch.state != RTCDataChannelState.RTCDataChannelOpen) {
        break;
      }
      final end = min(offset + _chunkSize, bytes.length);
      final encryptedChunk =
      await _crypto!.cifrarBytes(bytes.sublist(offset, end));
      ch.send(RTCDataChannelMessage.fromBinary(encryptedChunk));
      offset = end;
      if (++n % 8 == 0) {
        transferenciaProgresso = offset / max(1, bytes.length);
        notifyListeners();
        await Future.delayed(const Duration(milliseconds: 2));
      }
    }
    ficheiroEmTransferencia = null;
    transferenciaProgresso = 0.0;
    notifyListeners();
  }
  Future _receberBlocoBinario(Uint8List encryptedChunk) async {
    if (_rxFileName == null || _crypto == null) return;
    final plainChunk = await _crypto!.decifrarBytes(encryptedChunk);
    _rxChunks.add(plainChunk);
    _rxReceivedSize += plainChunk.length;
    transferenciaProgresso = _rxReceivedSize / max(1, _rxExpectedSize);
    notifyListeners();
    if (_rxReceivedSize >= _rxExpectedSize) {
      await _finalizarRececao();
    }
  }
  Future<void> _finalizarRececao() async {
    final nome = _rxFileName;
    if (nome == null) return;

    final total = Uint8List(_rxReceivedSize);
    int pos = 0;
    for (final c in _rxChunks) {
      total.setRange(pos, pos + c.length, c);
      pos += c.length;
    }
    final path = List<String>.from(_rxTargetPath);
    final id = _rxId;
    final silent = _rxSilent;
    _rxChunks.clear();
    _rxFileName = null;

    try {
      await BrowserFsInterop.escreverFicheiro(_rootDir!, path, nome, total);
      _enviarJson({'cmd': 'upload_ok', 'id': id, 'nome': nome});
      if (!silent) await _enviarLista(path);
    } catch (e) {
      _enviarJson({'cmd': 'upload_err', 'id': id, 'msg': '$e'});
    }

    ficheiroEmTransferencia = null;
    transferenciaProgresso = 0.0;
    notifyListeners();
  }

  void _setStatus(String novoStatus, {required bool online}) {
    status = novoStatus;
    conectado = online;
    notifyListeners();
  }

  void _setStatusSemMudarConexao(String novoStatus) {
    status = novoStatus;
    notifyListeners();
  }

  void encerrarSessao({bool manterEstadoBloqueio = false}) {
    _encerrado = true;
    _mqttTimer?.cancel();
    _negTimer?.cancel();
    _disconnTimer?.cancel();
    _descartarPeer();
    final m = _mqtt;
    _mqtt = null;
    if (m != null) {
      m.onDisconnected = null;
      try {
        m.disconnect();
      } catch (_) {}
    }
    conectado = false;
    if (!manterEstadoBloqueio) {
      status = 'Sessão encerrada pelo utilizador';
    }
    notifyListeners();
  }

  @override
  void dispose() {
    _disposed = true;
    encerrarSessao();
    super.dispose();
  }
}
