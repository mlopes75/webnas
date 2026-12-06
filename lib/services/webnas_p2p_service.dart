import 'dart:async';
import 'dart:convert';
import 'dart:js_interop';
import 'dart:js_interop_unsafe';
import 'dart:math';

import 'package:flutter/foundation.dart';
import 'package:mqtt_client/mqtt_browser_client.dart';
import 'package:mqtt_client/mqtt_client.dart';
import 'package:web/web.dart' as web;

import '../models/disco_item.dart';
import 'browser_fs_interop.dart';
import 'crypto_p2p_service.dart';

@JS('JSON.parse')
external web.RTCConfiguration _parseRtcConfig(String jsonStr);

class WebNasP2pService extends ChangeNotifier {
  static const int _chunkSize = 16 * 1024;
  static const int maxTentativasPin = 3;

  // Ordem: emqx primeiro (mais estável), depois hivemq, depois mosquitto.
  static const List<(String, int)> _brokers = [
    ('wss://broker.emqx.io/mqtt', 8084),
    ('wss://broker.hivemq.com/mqtt', 8884),
    ('wss://test.mosquitto.org', 8081),
  ];

  final String roomId;
  final String sessionKey;
  final bool isHost;
  final String _clientSenderId =
      'peer_${Random.secure().nextInt(99999999).toRadixString(16)}';

  MqttBrowserClient? _mqtt;
  web.RTCPeerConnection? _peer;
  web.RTCDataChannel? _channel;
  CryptoP2pService? _crypto;
  web.FileSystemDirectoryHandle? _rootDirHandle;

  Timer? _joinRetryTimer;
  Timer? _mqttTimer;
  Timer? _negTimer;
  Timer? _disconnTimer;

  bool _encerrado = false;
  bool _disposed = false;

  // --- WebRTC / sinalização ---
  int _peerGen = 0; // invalida callbacks de peers antigos
  String? _remotoSender;
  bool _remoteDescSet = false;
  bool _sinalLocalEnviado = false;
  final List<Map<String, dynamic>> _iceEntrada = [];
  final List<Map<String, dynamic>> _iceSaida = [];

  // Filas para garantir ordem (MQTT e DataChannel chegam com handlers async).
  Future<void> _filaSinalRx = Future.value();
  Future<void> _filaSinalTx = Future.value();
  Future<void> _filaRx = Future.value();

  // --- Estado visível na UI ---
  String status = 'A iniciar...';
  bool conectado = false;
  bool bloqueadoPorSeguranca = false;
  int tentativasFalhadas = 0;
  String? ultimoErro;

  List<String> currentPath = [];
  List<DiscoItem> itensAtuais = [];
  double transferenciaProgresso = 0.0;
  String? ficheiroEmTransferencia;

  // --- Receção de ficheiros ---
  final List<Uint8List> _rxChunks = [];
  String? _rxFileName;
  String? _rxMimeType;
  int _rxExpectedSize = 0;
  int _rxReceivedSize = 0;
  String _rxAction = 'download';
  List<String> _rxTargetPath = <String>[];
  String? _rxId;
  bool _rxSilent = false;

  // --- Upload com confirmação (ack) ---
  final Map<String, Completer<void>> _uploadAcks = {};
  int _uploadSeq = 0;

  JSFunction? _pageHideListener;

  WebNasP2pService({
    required this.roomId,
    required this.sessionKey,
    required this.isHost,
  });

  String get _topicSignal => 'webnas/v2/signal/$roomId';

  @override
  void notifyListeners() {
    if (!_disposed) super.notifyListeners();
  }

  // ===========================================================================
  // Arranque
  // ===========================================================================

  Future<void> iniciarHost(
      web.FileSystemDirectoryHandle dirHandle,
      String pin,
      ) async {
    _encerrado = false;
    _rootDirHandle = dirHandle;
    bloqueadoPorSeguranca = false;
    tentativasFalhadas = 0;
    _crypto = await CryptoP2pService.fromCredentials(
      sessionKey: sessionKey,
      pin: pin,
      roomId: roomId,
    );
    await _pedirWakeLock();

    final ok = await _ligarMqtt();
    if (!ok) {
      _agendarReligacaoMqtt();
      return;
    }
    _setStatus('A aguardar cliente (2FA ativo)...', online: false);
  }

  Future<void> iniciarCliente(String pin) async {
    _encerrado = false;
    bloqueadoPorSeguranca = false;
    _crypto = await CryptoP2pService.fromCredentials(
      sessionKey: sessionKey,
      pin: pin,
      roomId: roomId,
    );

    // Avisa o host quando o separador é fechado (não espera pelo timeout ICE).
    _pageHideListener = ((web.Event _) {
      _enviarJson({'cmd': 'bye'});
    }).toJS;
    web.window.addEventListener('pagehide', _pageHideListener!);

    final ok = await _ligarMqtt();
    if (!ok) _agendarReligacaoMqtt();
    _setStatus('A autenticar e procurar PC...', online: false);
    await _enviarSinal({'type': 'join'});
    _iniciarTentativasReconexaoCliente();
  }

  Future<void> _pedirWakeLock() async {
    try {
      final wl = web.window.navigator.getProperty<JSAny?>('wakeLock'.toJS);
      if (wl == null) return;
      final p = (wl as JSObject)
          .callMethod<JSAny?>('request'.toJS, 'screen'.toJS) as JSPromise;
      await p.toDart;
      debugPrint('[Energia] Wake Lock ativo.');
    } catch (_) {}
  }

  void _iniciarTentativasReconexaoCliente() {
    _joinRetryTimer?.cancel();
    _joinRetryTimer = Timer.periodic(const Duration(seconds: 3), (t) {
      if (_encerrado) {
        t.cancel();
      } else if (!conectado && _peer == null) {
        _enviarSinal({'type': 'join'});
      }
    });
  }

  // ===========================================================================
  // MQTT (sinalização)
  // ===========================================================================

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
        _setStatusSemMudarConexao('A ligar ao servidor de sinalização...');
        final client = MqttBrowserClient(
          url,
          'webnas_${isHost ? "host" : "cli"}_$_clientSenderId',
        );
        client.port = porta;
        client.setProtocolV311();
        client.websocketProtocols = MqttClientConstants.protocolsSingleDefault;
        client.keepAlivePeriod = 20;
        client.connectTimeoutPeriod = 5000;
        client.logging(on: false);

        // IMPORTANTE: NÃO usar withWillQos() sem will topic/will flag.
        // Pelo MQTT 3.1.1, Will QoS != 0 com Will Flag = 0 é inválido e os
        // brokers fecham a ligação, o que dava "nenhum broker acessível".
        client.connectionMessage = MqttConnectMessage()
            .withClientIdentifier(client.clientIdentifier)
            .startClean();

        await client.connect();
        if (client.connectionStatus?.state != MqttConnectionState.connected) {
          debugPrint('[MQTT] $url:$porta não ficou ligado '
              '(${client.connectionStatus})');
          continue;
        }

        _mqtt = client;
        client.onDisconnected = () {
          if (_encerrado) return;
          debugPrint('[MQTT] Ligação perdida — a religar...');
          if (_peer == null) {
            _setStatus('Sinalização perdida — a religar...', online: false);
          }
          _agendarReligacaoMqtt();
        };
        client.subscribe(_topicSignal, MqttQos.atLeastOnce);
        debugPrint('[MQTT] Ligado com sucesso a $url:$porta');

        client.updates!.listen(
              (List<MqttReceivedMessage<MqttMessage?>> events) {
            for (final event in events) {
              final rec = event.payload as MqttPublishMessage;
              final raw = MqttPublishPayload.bytesToStringAsString(
                rec.payload.message,
              );
              _enfileirarSinal(raw);
            }
          },
        );
        return true;
      } catch (e) {
        debugPrint('[MQTT] Falha em $url:$porta ($e), a tentar próximo...');
      }
    }

    _setStatus('Erro de rede: nenhum broker acessível (vai tentar de novo)',
        online: false);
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
        _setStatus(
          isHost ? 'A aguardar cliente (2FA ativo)...' : 'A procurar PC...',
          online: false,
        );
      }
    });
  }

  // Os sinais são processados um de cada vez e pela ordem de chegada.
  void _enfileirarSinal(String raw) {
    _filaSinalRx = _filaSinalRx
        .then((_) => _processarSinalRecebido(raw))
        .catchError((Object e) {
      debugPrint('[Sinal] erro: $e');
    });
  }

  // Os sinais são enviados um de cada vez, pela ordem em que foram pedidos.
  Future<void> _enviarSinal(Map<String, dynamic> payload) {
    _filaSinalTx = _filaSinalTx.then((_) async {
      final mqtt = _mqtt;
      if (mqtt == null || _crypto == null || bloqueadoPorSeguranca) return;
      payload['sender'] = _clientSenderId;
      final cifrado = await _crypto!.cifrarTexto(json.encode(payload));
      final builder = MqttClientPayloadBuilder()..addString(cifrado);
      mqtt.publishMessage(_topicSignal, MqttQos.atLeastOnce, builder.payload!);
    }).catchError((Object e) {
      debugPrint('[Sinal] falha ao enviar: $e');
    });
    return _filaSinalTx;
  }

  Future<void> _processarSinalRecebido(String cifrado) async {
    if (bloqueadoPorSeguranca || _crypto == null || _encerrado) return;

    Map<String, dynamic> data;
    try {
      final claro = await _crypto!.decifrarTexto(cifrado);
      data = json.decode(claro) as Map<String, dynamic>;
    } catch (_) {
      if (isHost) {
        tentativasFalhadas++;
        if (tentativasFalhadas >= maxTentativasPin) {
          bloqueadoPorSeguranca = true;
          _setStatus('BLOQUEADO: 3 tentativas com PIN errado!', online: false);
          encerrarSessao(manterEstadoBloqueio: true);
        } else {
          notifyListeners();
        }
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
          if (!isHost) return;
          if (_peer != null) {
            if (sender == _remotoSender) return; // já a negociar com ele
            debugPrint('[Host] Novo cliente ($sender) substitui o anterior.');
            _descartarPeer();
          }
          tentativasFalhadas = 0;
          _remotoSender = sender;
          await _criarPeer(true);
        case 'offer':
          if (isHost || _peer != null) return;
          _remotoSender = sender;
          await _criarPeer(false);
          await _aplicarDescricaoRemota(
            data['sdpType'] as String,
            data['sdp'] as String,
          );
          final answer = await _peer!.createAnswer().toDart;
          if (answer != null) {
            await _peer!
                .setLocalDescription(
              web.RTCLocalSessionDescriptionInit(
                type: answer.type,
                sdp: answer.sdp,
              ),
            )
                .toDart;
            await _enviarSinal({
              'type': 'answer',
              'to': _remotoSender,
              'sdp': answer.sdp,
              'sdpType': answer.type,
            });
            await _marcarSinalLocalEnviado();
          }
        case 'answer':
          if (!isHost || _peer == null || sender != _remotoSender) return;
          if (_remoteDescSet) return; // duplicado (QoS 1)
          await _aplicarDescricaoRemota(
            data['sdpType'] as String,
            data['sdp'] as String,
          );
        case 'ice':
          if (_peer == null || sender != _remotoSender) return;
          if (_remoteDescSet) {
            await _adicionarIce(data);
          } else {
            _iceEntrada.add(data); // guarda até haver remote description
          }
      }
    } catch (e) {
      debugPrint('Erro ao processar sinal P2P: $e');
    }
  }

  Future<void> _aplicarDescricaoRemota(String type, String sdp) async {
    await _peer!
        .setRemoteDescription(
      web.RTCSessionDescriptionInit(type: type, sdp: sdp),
    )
        .toDart;
    _remoteDescSet = true;
    final pendentes = List<Map<String, dynamic>>.from(_iceEntrada);
    _iceEntrada.clear();
    for (final c in pendentes) {
      await _adicionarIce(c);
    }
  }

  Future<void> _adicionarIce(Map<String, dynamic> data) async {
    try {
      final init = web.RTCIceCandidateInit(
        candidate: data['candidate'] as String,
        sdpMid: data['sdpMid'] as String?,
        sdpMLineIndex: (data['sdpMLineIndex'] as num?)?.toInt(),
      );
      await _peer?.addIceCandidate(init).toDart;
    } catch (e) {
      debugPrint('[ICE] erro a adicionar candidato: $e');
    }
  }

  // Os candidatos locais só saem depois da offer/answer, para chegarem depois.
  Future<void> _marcarSinalLocalEnviado() async {
    _sinalLocalEnviado = true;
    final pendentes = List<Map<String, dynamic>>.from(_iceSaida);
    _iceSaida.clear();
    for (final c in pendentes) {
      await _enviarSinal(c);
    }
  }

  // ===========================================================================
  // WebRTC
  // ===========================================================================

  Future<void> _criarPeer(bool initiator) async {
    if (_peer != null) return;

    final gen = ++_peerGen;
    _remoteDescSet = false;
    _sinalLocalEnviado = false;
    _iceEntrada.clear();
    _iceSaida.clear();

    try {
      const stunHost = 'stun.l.google.com';
      const turnHost = 'global.relay.metered.ca';
      final cfgJson = json.encode({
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
      _peer = web.RTCPeerConnection(_parseRtcConfig(cfgJson));
      debugPrint('[WebRTC] RTCPeerConnection criado com STUN + TURN.');
    } catch (e) {
      debugPrint('[WebRTC] Aviso ICE ($e), a usar RTCPeerConnection nativo...');
      _peer = web.RTCPeerConnection();
    }
    final peer = _peer!;

    // Sem este handler nenhum candidato ICE é enviado e a ligação nunca abre.
    peer.onicecandidate = (web.RTCPeerConnectionIceEvent e) {
      if (gen != _peerGen) return;
      final c = e.candidate;
      if (c == null) return;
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
    }.toJS;

    peer.onconnectionstatechange = (web.Event _) {
      if (gen != _peerGen) return;
      final st = peer.connectionState;
      debugPrint('[WebRTC] state -> $st');
      if (st == 'connected') {
        _negTimer?.cancel();
        _disconnTimer?.cancel();
        _setStatus('Conectado P2P (2FA + AES-256)', online: true);
      } else if (st == 'failed' || st == 'closed') {
        _aoPerderLigacao(gen);
      } else if (st == 'disconnected') {
        // pode recuperar sozinho; dá uns segundos antes de desistir
        _disconnTimer?.cancel();
        _disconnTimer = Timer(const Duration(seconds: 5), () {
          if (gen == _peerGen && peer.connectionState != 'connected') {
            _aoPerderLigacao(gen);
          }
        });
      }
    }.toJS;

    // Se a negociação encravar, recomeça (host volta a aceitar 'join').
    _negTimer?.cancel();
    _negTimer = Timer(const Duration(seconds: 25), () {
      if (gen == _peerGen && !conectado) {
        debugPrint('[WebRTC] Negociação expirou.');
        _aoPerderLigacao(gen);
      }
    });

    if (initiator) {
      final ch = peer.createDataChannel(
        'nas-channel',
        web.RTCDataChannelInit(ordered: true),
      );
      _configurarCanal(ch, gen);
      final offer = await peer.createOffer().toDart;
      if (offer != null) {
        await peer
            .setLocalDescription(
          web.RTCLocalSessionDescriptionInit(
            type: offer.type,
            sdp: offer.sdp,
          ),
        )
            .toDart;
        await _enviarSinal({
          'type': 'offer',
          'to': _remotoSender,
          'sdp': offer.sdp,
          'sdpType': offer.type,
        });
        await _marcarSinalLocalEnviado();
      }
    } else {
      peer.ondatachannel = (web.RTCDataChannelEvent e) {
        if (gen != _peerGen) return;
        _configurarCanal(e.channel, gen);
      }.toJS;
    }
  }

  /// Fecha o peer atual sem mexer no MQTT. O host continua a escutar 'join'.
  void _descartarPeer() {
    _peerGen++; // ignora eventos tardios do peer antigo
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
    _resetRx();
    for (final c in _uploadAcks.values) {
      if (!c.isCompleted) c.completeError(Exception('ligação perdida'));
    }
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
    if (isHost) {
      if (!bloqueadoPorSeguranca) {
        _setStatus('Cliente desligado — a aguardar nova ligação...',
            online: false);
      }
    } else {
      _setStatus('Ligação perdida — a tentar religar...', online: false);
      _iniciarTentativasReconexaoCliente();
    }
  }

  void _configurarCanal(web.RTCDataChannel ch, int gen) {
    _channel = ch;
    ch.binaryType = 'arraybuffer';

    ch.onopen = (web.Event _) {
      if (gen != _peerGen) return;
      _negTimer?.cancel();
      _setStatus('Disco Virtual Ativo (2FA + AES-256)', online: true);
      if (!isHost) pedirListaPasta(<String>[]);
    }.toJS;

    ch.onclose = (web.Event _) {
      if (gen != _peerGen) return;
      _aoPerderLigacao(gen);
    }.toJS;

    // Cada mensagem entra numa fila: cifrar/decifrar é async e, sem fila,
    // blocos e cabeçalhos podiam ser processados fora de ordem.
    ch.onmessage = (web.MessageEvent event) {
      if (gen != _peerGen) return;
      final raw = event.data;
      _filaRx = _filaRx.then((_) => _tratarMensagem(raw)).catchError(
            (Object e) {
          debugPrint('[RX] erro: $e');
        },
      );
    }.toJS;
  }

  // ===========================================================================
  // Protocolo (comandos)
  // ===========================================================================

  Future<void> _tratarMensagem(JSAny? raw) async {
    if (raw.isA<JSArrayBuffer>()) {
      final buf = (raw as JSArrayBuffer).toDart.asUint8List();
      await _receberBlocoBinario(buf);
      return;
    }
    if (!raw.isA<JSString>()) return;

    final msg = json.decode((raw as JSString).toDart) as Map<String, dynamic>;
    final cmd = msg['cmd'] as String?;

    if (cmd == 'bye' && isHost) {
      debugPrint('[Host] Cliente fechou a sala; continua a escutar.');
      _aoPerderLigacao(_peerGen);
      return;
    }

    if (isHost) {
      await _comandoHost(cmd, msg);
    } else {
      await _comandoCliente(cmd, msg);
    }
  }

  bool _nomeSeguro(String n) =>
      n.isNotEmpty &&
          n != '.' &&
          n != '..' &&
          !n.contains('/') &&
          !n.contains('\\');

  bool _caminhoSeguro(List<String> p) => p.every(_nomeSeguro);

  Future<void> _enviarLista(List<String> path) async {
    final itens = await BrowserFsInterop.listarItens(_rootDirHandle!, path);
    _enviarJson({
      'cmd': 'list_res',
      'path': path,
      'itens': itens.map((e) => e.toMap()).toList(),
    });
  }

  Future<void> _comandoHost(String? cmd, Map<String, dynamic> msg) async {
    final path = List<String>.from(msg['path'] ?? const <String>[]);
    if (!_caminhoSeguro(path)) {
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
          final action = (msg['action'] ?? 'download') as String;
          final (bytes, mime) =
          await BrowserFsInterop.lerFicheiro(_rootDirHandle!, path, nome);
          await _enviarBytesEmBlocos(
            nome: nome,
            bytes: bytes,
            mime: mime,
            action: action,
            path: path,
          );
        case 'upload_start':
          final nome = msg['nome'] as String;
          if (!_nomeSeguro(nome)) throw Exception('Nome inválido');
          await _iniciarRececaoBinaria(
            nome: nome,
            mime: (msg['mime'] ?? 'application/octet-stream') as String,
            size: (msg['size'] as num).toInt(),
            action: 'upload',
            path: path,
            id: msg['id'] as String?,
            silent: msg['silent'] == true,
          );
        case 'mkdir':
          final nome = msg['nome'] as String;
          if (!_nomeSeguro(nome)) throw Exception('Nome inválido');
          await BrowserFsInterop.criarPasta(_rootDirHandle!, path, nome);
          await _enviarLista(path);
        case 'delete':
          final nome = msg['nome'] as String;
          if (!_nomeSeguro(nome)) throw Exception('Nome inválido');
          await BrowserFsInterop.eliminarItem(_rootDirHandle!, path, nome);
          await _enviarLista(path);
      }
    } catch (e) {
      debugPrint('[Host] erro no comando $cmd: $e');
      _enviarJson({'cmd': 'erro', 'msg': '$e'});
    }
  }

  Future<void> _comandoCliente(String? cmd, Map<String, dynamic> msg) async {
    switch (cmd) {
      case 'list_res':
        currentPath = List<String>.from(msg['path'] ?? const <String>[]);
        itensAtuais = (msg['itens'] as List)
            .map((e) => DiscoItem.fromMap(Map<String, dynamic>.from(e)))
            .toList();
        notifyListeners();
      case 'file_start':
        await _iniciarRececaoBinaria(
          nome: msg['nome'] as String,
          mime: (msg['mime'] ?? 'application/octet-stream') as String,
          size: (msg['size'] as num).toInt(),
          action: (msg['action'] ?? 'download') as String,
          path: <String>[],
        );
      case 'upload_ok':
        final c = _uploadAcks[msg['id']];
        if (c != null && !c.isCompleted) c.complete();
      case 'upload_err':
        final c = _uploadAcks[msg['id']];
        if (c != null && !c.isCompleted) {
          c.completeError(Exception(msg['msg'] ?? 'erro no host'));
        }
      case 'erro':
        ultimoErro = (msg['msg'] ?? 'Erro no host').toString();
        notifyListeners();
    }
  }

  void _enviarJson(Map<String, dynamic> map) {
    final ch = _channel;
    if (ch != null && ch.readyState == 'open') {
      ch.send(json.encode(map).toJS);
    }
  }

  // ===========================================================================
  // API usada pela UI
  // ===========================================================================

  void pedirListaPasta(List<String> path) {
    _enviarJson({'cmd': 'list', 'path': path});
  }

  void pedirFicheiro(String nome, {String action = 'download'}) {
    _enviarJson({
      'cmd': 'get_file',
      'path': currentPath,
      'nome': nome,
      'action': action,
    });
  }

  void criarPastaRemota(String nome) {
    _enviarJson({'cmd': 'mkdir', 'path': currentPath, 'nome': nome});
  }

  void eliminarRemoto(String nome) {
    _enviarJson({'cmd': 'delete', 'path': currentPath, 'nome': nome});
  }

  /// Compatibilidade: envia um único ficheiro para a pasta atual.
  Future<void> enviarFicheiroParaHost(
      String nome,
      Uint8List bytes,
      String mime,
      ) async {
    await _enviarComAck(
      nome: nome,
      bytes: bytes,
      mime: mime,
      path: List<String>.from(currentPath),
      silent: false,
    );
  }

  /// Envia vários ficheiros, ou uma pasta inteira (input com webkitdirectory).
  /// Usa `webkitRelativePath` para recriar as subpastas no host.
  Future<void> enviarFicheirosParaHost(List<web.File> files) async {
    if (!conectado || files.isEmpty) return;
    final base = List<String>.from(currentPath);
    ultimoErro = null;
    int feitos = 0;
    try {
      for (var i = 0; i < files.length; i++) {
        final f = files[i];
        final rel =
        f.webkitRelativePath.isNotEmpty ? f.webkitRelativePath : f.name;
        final partes = rel.split('/').where((p) => p.isNotEmpty).toList();
        if (partes.isEmpty) continue;
        final nome = partes.removeLast();
        final buffer = await f.arrayBuffer().toDart;
        final bytes = buffer.toDart.asUint8List();
        await _enviarComAck(
          nome: nome,
          bytes: bytes,
          mime: f.type.isEmpty ? 'application/octet-stream' : f.type,
          path: [...base, ...partes],
          silent: true,
          rotulo: files.length > 1
              ? '$nome (${i + 1}/${files.length})'
              : nome,
        );
        feitos++;
      }
    } catch (e) {
      ultimoErro = 'Envio interrompido ($feitos/${files.length}): $e';
    } finally {
      ficheiroEmTransferencia = null;
      transferenciaProgresso = 0.0;
      notifyListeners();
    }
    if (conectado) pedirListaPasta(base);
  }

  Future<void> _enviarComAck({
    required String nome,
    required Uint8List bytes,
    required String mime,
    required List<String> path,
    required bool silent,
    String? rotulo,
  }) async {
    final id = '${DateTime.now().microsecondsSinceEpoch}_${_uploadSeq++}';
    final c = Completer<void>();
    c.future.ignore();
    _uploadAcks[id] = c;
    try {
      final ok = await _enviarBytesEmBlocos(
        nome: nome,
        bytes: bytes,
        mime: mime,
        action: 'upload',
        path: path,
        extra: {'id': id, 'silent': silent},
        rotulo: rotulo,
        manterRotulo: true,
      );
      if (!ok) throw Exception('canal fechado durante o envio');
      await c.future.timeout(const Duration(minutes: 2));
    } finally {
      _uploadAcks.remove(id);
    }
  }

  // ===========================================================================
  // Transferência de ficheiros
  // ===========================================================================

  Future<bool> _enviarBytesEmBlocos({
    required String nome,
    required Uint8List bytes,
    required String mime,
    required String action,
    required List<String> path,
    Map<String, dynamic> extra = const {},
    String? rotulo,
    bool manterRotulo = false,
  }) async {
    final ch = _channel;
    if (ch == null || ch.readyState != 'open' || _crypto == null) return false;

    ficheiroEmTransferencia = rotulo ?? nome;
    transferenciaProgresso = 0.01;
    notifyListeners();

    _enviarJson({
      'cmd': action == 'upload' ? 'upload_start' : 'file_start',
      'nome': nome,
      'mime': mime,
      'size': bytes.length,
      'action': action,
      'path': path,
      ...extra,
    });

    int offset = 0;
    int n = 0;
    bool completo = true;
    while (offset < bytes.length) {
      if (_channel != ch || ch.readyState != 'open') {
        completo = false;
        break;
      }
      if ((ch.bufferedAmount ?? 0) > 512 * 1024) {
        await Future.delayed(const Duration(milliseconds: 20));
        continue;
      }
      final end = min(offset + _chunkSize, bytes.length);
      final encryptedChunk = await _crypto!.cifrarBytes(bytes.sublist(offset, end));
      if (_channel != ch || ch.readyState != 'open') {
        completo = false;
        break;
      }
      ch.send(encryptedChunk.buffer.toJS);
      offset = end;
      if (++n % 8 == 0) {
        transferenciaProgresso = offset / max(1, bytes.length);
        notifyListeners();
        await Future.delayed(Duration.zero);
      }
    }

    if (!manterRotulo || !completo) {
      ficheiroEmTransferencia = null;
      transferenciaProgresso = 0.0;
      notifyListeners();
    }
    return completo;
  }

  Future<void> _iniciarRececaoBinaria({
    required String nome,
    required String mime,
    required int size,
    required String action,
    required List<String> path,
    String? id,
    bool silent = false,
  }) async {
    _resetRx();
    _rxFileName = nome;
    _rxMimeType = mime;
    _rxExpectedSize = size;
    _rxReceivedSize = 0;
    _rxAction = action;
    _rxTargetPath = List<String>.from(path);
    _rxId = id;
    _rxSilent = silent;
    ficheiroEmTransferencia = nome;
    transferenciaProgresso = 0.01;
    notifyListeners();

    // Ficheiro vazio: não vem nenhum bloco, por isso termina já.
    if (size == 0) await _finalizarRececao();
  }

  void _resetRx() {
    _rxChunks.clear();
    _rxFileName = null;
    _rxMimeType = null;
    _rxExpectedSize = 0;
    _rxReceivedSize = 0;
    _rxId = null;
    _rxSilent = false;
  }

  Future<void> _receberBlocoBinario(Uint8List encryptedChunk) async {
    if (_rxFileName == null) return; // bloco sem cabeçalho: ignora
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
    final mime = _rxMimeType ?? 'application/octet-stream';
    final acao = _rxAction;
    final path = List<String>.from(_rxTargetPath);
    final id = _rxId;
    final silent = _rxSilent;
    _resetRx();

    if (isHost && acao == 'upload') {
      try {
        await BrowserFsInterop.escreverFicheiro(
          _rootDirHandle!,
          path,
          nome,
          total,
        );
        _enviarJson({'cmd': 'upload_ok', 'id': id, 'nome': nome});
        if (!silent) await _enviarLista(path);
      } catch (e) {
        debugPrint('[Upload Host] Erro ao gravar ficheiro: $e');
        _enviarJson({'cmd': 'upload_err', 'id': id, 'msg': '$e'});
      }
    } else if (!isHost) {
      final blob = web.Blob(
        [total.toJS].toJS,
        web.BlobPropertyBag(type: mime),
      );
      final url = web.URL.createObjectURL(blob);
      if (acao == 'open') {
        web.window.open(url, '_blank');
      } else {
        final anchor = web.document.createElement('a') as web.HTMLAnchorElement;
        anchor.href = url;
        anchor.download = nome;
        anchor.click();
      }
      Timer(const Duration(minutes: 1), () => web.URL.revokeObjectURL(url));
    }

    ficheiroEmTransferencia = null;
    transferenciaProgresso = 0.0;
    notifyListeners();
  }

  // ===========================================================================
  // Estado / encerramento
  // ===========================================================================

  void _setStatus(String novoStatus, {required bool online}) {
    status = novoStatus;
    conectado = online;
    notifyListeners();
  }

  void _setStatusSemMudarConexao(String novoStatus) {
    status = novoStatus;
    notifyListeners();
  }

  /// Encerra tudo (MQTT incluído). Só é chamado quando o utilizador fecha a
  /// porta, sai do ecrã, ou por bloqueio de segurança. Se o CLIENTE sair, o
  /// host NÃO passa por aqui: só descarta o peer e continua a escutar 'join'.
  void encerrarSessao({bool manterEstadoBloqueio = false}) {
    if (!isHost) _enviarJson({'cmd': 'bye'});
    _encerrado = true;
    _joinRetryTimer?.cancel();
    _mqttTimer?.cancel();
    _negTimer?.cancel();
    _disconnTimer?.cancel();
    if (_pageHideListener != null) {
      web.window.removeEventListener('pagehide', _pageHideListener!);
      _pageHideListener = null;
    }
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