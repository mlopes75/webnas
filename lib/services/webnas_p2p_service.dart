import 'dart:async';
import 'dart:convert';
import 'dart:js_interop';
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

@JS('navigator.wakeLock.request')
external JSPromise<JSAny> _requestWakeLock(String type);

class WebNasP2pService extends ChangeNotifier {
  static const int _chunkSize = 16 * 1024;
  static const int maxTentativasPin = 3;

  final String roomId;
  final String sessionKey;
  final bool isHost;
  final String _clientSenderId =
      'peer_${Random.secure().nextInt(99999999).toRadixString(16)}';

  MqttBrowserClient? _mqtt;
  web.RTCPeerConnection? _peer;
  web.RTCDataChannel? _channel;
  CryptoP2pService? _crypto;
  Timer? _joinRetryTimer;
  Timer? _disconnectGraceTimer;

  web.FileSystemDirectoryHandle? _rootDirHandle;

  String status = 'A iniciar...';
  bool conectado = false;
  bool bloqueadoPorSeguranca = false;
  int tentativasFalhadas = 0;

  List<String> currentPath = [];
  List<DiscoItem> itensAtuais = [];
  double transferenciaProgresso = 0.0;
  String? ficheiroEmTransferencia;

  final List<Uint8List> _rxChunks = [];
  String? _rxFileName;
  String? _rxMimeType;
  int _rxExpectedSize = 0;
  int _rxReceivedSize = 0;
  String _rxAction = 'download';
  List<String> _rxTargetPath = <String>[];

  int _revisaoDisco = 0;
  int get revisaoDisco => _revisaoDisco;

  void _notificarAlteracaoDisco() {
    _revisaoDisco++;
    notifyListeners();
  }

  WebNasP2pService({
    required this.roomId,
    required this.sessionKey,
    required this.isHost,
  });

  String get _topicSignal => 'webnas/v2/signal/$roomId';

  Future<void> iniciarHost(
      web.FileSystemDirectoryHandle dirHandle,
      String pin,
      ) async {
    _rootDirHandle = dirHandle;
    bloqueadoPorSeguranca = false;
    tentativasFalhadas = 0;
    _crypto = await CryptoP2pService.fromCredentials(
      sessionKey: sessionKey,
      pin: pin,
      roomId: roomId,
    );
    try {
      await _requestWakeLock('screen').toDart;
    } catch (_) {}

    await _ligarMqtt();
    _setStatus('A aguardar telemóvel (2FA ativo)...', online: false);
  }

  Future<void> iniciarCliente(String pin) async {
    bloqueadoPorSeguranca = false;
    _crypto = await CryptoP2pService.fromCredentials(
      sessionKey: sessionKey,
      pin: pin,
      roomId: roomId,
    );
    await _ligarMqtt();
    _setStatus('A autenticar e procurar PC...', online: false);

    await _enviarSinal({'type': 'join'});
    _iniciarTentativasReconexaoCliente();
  }

  void _iniciarTentativasReconexaoCliente() {
    _joinRetryTimer?.cancel();
    _joinRetryTimer = Timer.periodic(const Duration(seconds: 3), (t) {
      if (conectado && _channel?.readyState == 'open') {
        t.cancel();
      } else if (_peer == null) {
        _enviarSinal({'type': 'join'});
      }
    });
  }

  Future<void> _ligarMqtt() async {
    final brokers = [
      ('wss://test.mosquitto.org', 8081),
      ('wss://broker.emqx.io/mqtt', 8084),
      ('wss://https://hivemq.com/mqtt', 8884),
    ];

    Exception? ultimoErro;

    for (final (url, porta) in brokers) {
      try {
        _setStatus('A ligar ao servidor de sinalização...', online: false);
        final client = MqttBrowserClient(
          url,
          'webnas_${isHost ? "host" : "cli"}_$_clientSenderId',
        );
        client.port = porta;
        client.websocketProtocols = MqttClientConstants.protocolsSingleDefault;
        client.keepAlivePeriod = 20;
        client.connectTimeoutPeriod = 5000;
        client.logging(on: false);

        final connMessage = MqttConnectMessage()
            .withClientIdentifier(client.clientIdentifier)
            .startClean()
            .withWillQos(MqttQos.atLeastOnce);
        client.connectionMessage = connMessage;

        await client.connect();
        if (client.connectionStatus?.state == MqttConnectionState.connected) {
          _mqtt = client;
          client.subscribe(_topicSignal, MqttQos.atLeastOnce);
          debugPrint('[MQTT] Ligado com sucesso a $url:$porta');

          client.updates!.listen(
                (List<MqttReceivedMessage<MqttMessage?>> events) async {
              for (final event in events) {
                final recMess = event.payload as MqttPublishMessage;
                final rawText = MqttPublishPayload.bytesToStringAsString(
                  recMess.payload.message,
                );
                await _processarSinalRecebido(rawText);
              }
            },
          );
          return;
        }
      } catch (e) {
        debugPrint('[MQTT] Falha em $url:$porta ($e), a tentar próximo...');
        ultimoErro = Exception(e.toString());
      }
    }

    _setStatus('Erro de rede: nenhum broker acessível', online: false);
    if (ultimoErro != null) throw ultimoErro;
  }

  Future<void> _enviarSinal(Map<String, dynamic> payload) async {
    if (_mqtt == null || _crypto == null || bloqueadoPorSeguranca) return;
    payload['sender'] = _clientSenderId;
    final cifrado = await _crypto!.cifrarTexto(json.encode(payload));
    final builder = MqttClientPayloadBuilder();
    builder.addString(cifrado);
    _mqtt!.publishMessage(_topicSignal, MqttQos.atLeastOnce, builder.payload!);
  }

  Future<void> _processarSinalRecebido(String cifrado) async {
    if (bloqueadoPorSeguranca || _crypto == null) return;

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

    if (data['sender'] == _clientSenderId) return;

    try {
      final type = data['type'];
      if (type == 'join' && isHost) {
// Se havia uma ligação antiga morta/fechada, limpa antes de aceitar a nova
        if (_peer != null) {
          final st = _peer!.connectionState;
          if (st == 'failed' || st == 'closed' || _channel?.readyState != 'open') {
            _limparPeerAtual();
          } else {
            return;
          }
        }
        tentativasFalhadas = 0;
        await _criarPeer(true);
      } else if (type == 'offer' && !isHost) {
        if (_peer != null) {
          _limparPeerAtual();
        }
        await _criarPeer(false);
        await _peer!.setRemoteDescription(
          web.RTCSessionDescriptionInit(
            type: data['sdpType'] as String,
            sdp: data['sdp'] as String,
          ),
        ).toDart;
        final answer = await _peer!.createAnswer().toDart;
        if (answer != null) {
          await _peer!.setLocalDescription(
            web.RTCLocalSessionDescriptionInit(
              type: answer.type,
              sdp: answer.sdp,
            ),
          ).toDart;
          await _enviarSinal({
            'type': 'answer',
            'sdp': answer.sdp,
            'sdpType': answer.type,
          });
        }
      } else if (type == 'answer' && isHost) {
        if (_peer != null && _peer!.signalingState == 'have-local-offer') {
          await _peer!.setRemoteDescription(
            web.RTCSessionDescriptionInit(
              type: data['sdpType'] as String,
              sdp: data['sdp'] as String,
            ),
          ).toDart;
        }
      } else if (type == 'ice' && _peer != null) {
        final candObj = {
          'candidate': data['candidate'],
          if (data['sdpMid'] != null) 'sdpMid': data['sdpMid'],
          if (data['sdpMLineIndex'] != null)
            'sdpMLineIndex': data['sdpMLineIndex'],
        }.jsify() as web.RTCIceCandidateInit;
        await _peer!.addIceCandidate(candObj).toDart;
      }
    } catch (e) {
      debugPrint('Erro ao processar sinal P2P: $e');
    }
  }

  void _limparPeerAtual() {
    _disconnectGraceTimer?.cancel();
    try {
      _channel?.close();
    } catch (_) {}
    try {
      _peer?.close();
    } catch (_) {}
    _channel = null;
    _peer = null;
  }

  Future<void> _criarPeer(bool initiator) async {
    if (_peer != null) return;

    try {
      final stunHost = 'stun.l.google.com';
      final stunHost2 = 'stun1.l.google.com';
      const turnHost = 'global.relay.metered.ca';
      final cfgJson = json.encode({
        'iceServers': [
          {'urls': 'stun:$stunHost:19302'},
          {'urls': 'stun:$stunHost2:19302'},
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
    } catch (e) {
      _peer = web.RTCPeerConnection();
    }

    _peer!.onicecandidate = (web.RTCPeerConnectionIceEvent e) {
      final c = e.candidate;
      if (c != null) {
        _enviarSinal({
          'type': 'ice',
          'candidate': c.candidate,
          'sdpMid': c.sdpMid,
          'sdpMLineIndex': c.sdpMLineIndex,
        });
      }
    }.toJS;

    _peer!.onconnectionstatechange = (web.Event _) {
      final st = _peer?.connectionState ?? '';
      debugPrint('[WebRTC] connectionState -> $st');

      if (st == 'connected' || st == 'completed') {
        _disconnectGraceTimer?.cancel();
        _setStatus('Conectado P2P (2FA + AES-256)', online: true);
      } else if (st == 'disconnected') {
// Dá 4 segundos de tolerância antes de derrubar (evita falsos positivos no Windows)
        _disconnectGraceTimer?.cancel();
        _disconnectGraceTimer = Timer(const Duration(seconds: 4), () {
          if (_peer?.connectionState == 'disconnected' ||
              _peer?.connectionState == 'failed') {
            _tratarQuedaLigacao();
          }
        });
      } else if (st == 'failed' || st == 'closed') {
        _tratarQuedaLigacao();
      }
    }.toJS;
    if (initiator) {
      _channel = _peer!.createDataChannel(
        'nas-channel',
        web.RTCDataChannelInit(ordered: true),
      );
      _configurarCanal();
      final offer = await _peer!.createOffer().toDart;
      if (offer != null) {
        await _peer!.setLocalDescription(
          web.RTCLocalSessionDescriptionInit(
            type: offer.type,
            sdp: offer.sdp,
          ),
        ).toDart;
        await _enviarSinal({
          'type': 'offer',
          'sdp': offer.sdp,
          'sdpType': offer.type,
        });
      }
    } else {
      _peer!.ondatachannel = (web.RTCDataChannelEvent e) {
        _channel = e.channel;
        _configurarCanal();
      }.toJS;
    }
  }
  void _tratarQuedaLigacao() {
    _limparPeerAtual();
    if (isHost && !bloqueadoPorSeguranca) {
      _setStatus(
        'Telemóvel desligado — A aguardar nova ligação...',
        online: false,
      );
    } else {
      _setStatus('Ligação perdida — A tentar religar...', online: false);
      _iniciarTentativasReconexaoCliente();
    }
  }
  void _configurarCanal() {
    _channel!.binaryType = 'arraybuffer';
    _channel!.onopen = (web.Event _) {
      _disconnectGraceTimer?.cancel();
      _setStatus('Disco Virtual Ativo (2FA + AES-256)', online: true);
      if (!isHost) {
        pedirListaPasta([]);
      }
    }.toJS;
    _channel!.onclose = (web.Event _) {
      _tratarQuedaLigacao();
    }.toJS;
    _channel!.onmessage = (web.MessageEvent event) {
      () async {
        final rawData = event.data;
        if (rawData.isA()) {
          final buf = (rawData as JSArrayBuffer).toDart.asUint8List();
          await _receberBlocoBinario(buf);
          return;
        }
        final text = (rawData as JSString).toDart;
        final msg = json.decode(text) as Map<String, dynamic>;
        if (isHost) {
          final cmd = msg['cmd'];
          final List<String> path =
          (msg['path'] as List? ?? const []).map((e) => e.toString()).toList();
          if (cmd == 'list') {
            final itens =
                await BrowserFsInterop.listarItens(_rootDirHandle!, path);
            _enviarJson({
              'cmd': 'list_res',
              'path': path,
              'itens': itens.map((e) => e.toMap()).toList(),
            });
          } else if (cmd == 'get_file') {
            final nome = msg['nome'] as String;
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
          } else if (cmd == 'upload_start') {
            _iniciarRececaoBinaria(
              nome: msg['nome'],
              mime: msg['mime'] ?? 'application/octet-stream',
              size: msg['size'],
              action: 'upload',
              path: path,
            );
          } else if (cmd == 'mkdir') {
            await BrowserFsInterop.criarPasta(
                _rootDirHandle!, path, msg['nome']);
            _notificarAlteracaoDisco();
            final itens =
                await BrowserFsInterop.listarItens(_rootDirHandle!, path);
            _enviarJson({
              'cmd': 'list_res',
              'path': path,
              'itens': itens.map((e) => e.toMap()).toList(),
            });
          } else if (cmd == 'delete') {
            await BrowserFsInterop.eliminarItem(
                _rootDirHandle!, path, msg['nome']);
            _notificarAlteracaoDisco();
            final itens =
                await BrowserFsInterop.listarItens(_rootDirHandle!, path);
            _enviarJson({
              'cmd': 'list_res',
              'path': path,
              'itens': itens.map((e) => e.toMap()).toList(),
            });
          }
        } else {
          final cmd = msg['cmd'];
          if (cmd == 'list_res') {
            currentPath = List.from(msg['path'] ?? []);
            itensAtuais = (msg['itens'] as List)
                .map((e) => DiscoItem.fromMap(Map<String, dynamic>.from(e)))
                .toList();
            notifyListeners();
          } else if (cmd == 'file_start') {
            _iniciarRececaoBinaria(
              nome: msg['nome'],
              mime: msg['mime'] ?? 'application/octet-stream',
              size: msg['size'],
              action: msg['action'] ?? 'download',
              path: [],
            );
          }
        }
      }();
    }.toJS;
  }
  void _enviarJson(Map<String, dynamic> map) {
    if (_channel?.readyState == 'open') {
      _channel!.send(json.encode(map).toJS);
    }
  }
  void pedirListaPasta(List path) {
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
  void criarPastaRemotaNoCaminho(List path, String nome) {
    _enviarJson({'cmd': 'mkdir', 'path': path, 'nome': nome});
  }
  Future enviarFicheiroParaHost(
      String nome,
      Uint8List bytes,
      String mime, {
        List? subPath,
      }) async {
    await _enviarBytesEmBlocos(
      nome: nome,
      bytes: bytes,
      mime: mime,
      action: 'upload',
      path: subPath ?? currentPath,
    );
  }
  Future _enviarBytesEmBlocos({
    required String nome,
    required Uint8List bytes,
    required String mime,
    required String action,
    required List path,
  }) async {
    ficheiroEmTransferencia = nome;
    transferenciaProgresso = 0.01;
    notifyListeners();
    _enviarJson({
      'cmd': action == 'upload' ? 'upload_start' : 'file_start',
      'nome': nome,
      'mime': mime,
      'size': bytes.length,
      'action': action,
      'path': path,
    });
    int offset = 0;
    while (offset < bytes.length) {
      if (_channel == null || _channel!.readyState != 'open') break;
      if ((_channel!.bufferedAmount) > 512 * 1024) {
        await Future.delayed(const Duration(milliseconds: 20));
        continue;
      }
      final end = min(offset + _chunkSize, bytes.length);
      final chunk = bytes.sublist(offset, end);
      final encryptedChunk = await _crypto!.cifrarBytes(chunk);
      _channel!.send(encryptedChunk.buffer.toJS);
      offset = end;
      transferenciaProgresso = offset / max(1, bytes.length);
      notifyListeners();
      await Future.delayed(const Duration(milliseconds: 2));
    }
    ficheiroEmTransferencia = null;
    transferenciaProgresso = 0.0;
    notifyListeners();
  }
  void _iniciarRececaoBinaria({
    required String nome,
    required String mime,
    required int size,
    required String action,
    required List path,
  }) {
    _rxChunks.clear();
    _rxFileName = nome;
    _rxMimeType = mime;
    _rxExpectedSize = size;
    _rxReceivedSize = 0;
    _rxAction = action;
    _rxTargetPath = List.from(path);
    ficheiroEmTransferencia = nome;
    transferenciaProgresso = 0.01;
    notifyListeners();
  }
  Future _receberBlocoBinario(Uint8List encryptedChunk) async {
    final plainChunk = await _crypto!.decifrarBytes(encryptedChunk);
    _rxChunks.add(plainChunk);
    _rxReceivedSize += plainChunk.length;
    transferenciaProgresso = _rxReceivedSize / max(1, _rxExpectedSize);
    notifyListeners();
    if (_rxReceivedSize >= _rxExpectedSize && _rxFileName != null) {
      final totalBytes = Uint8List(_rxReceivedSize);
      int pos = 0;
      for (final c in _rxChunks) {
        totalBytes.setRange(pos, pos + c.length, c);
        pos += c.length;
      }
      if (isHost && _rxAction == 'upload') {
        try {
          await BrowserFsInterop.escreverFicheiro(
            _rootDirHandle!,
            _rxTargetPath,
            _rxFileName!,
            totalBytes,
          );
          _notificarAlteracaoDisco();
          final itens = await BrowserFsInterop.listarItens(
              _rootDirHandle!, _rxTargetPath);
          _enviarJson({
            'cmd': 'list_res',
            'path': _rxTargetPath,
            'itens': itens.map((e) => e.toMap()).toList(),
          });
        } catch (e) {
          debugPrint('[Upload Host] Erro ao gravar ficheiro: $e');
        }
      } else if (!isHost) {
        final blob = web.Blob(
          [totalBytes.toJS].toJS,
          web.BlobPropertyBag(type: _rxMimeType ?? 'application/octet-stream'),
        );
        final url = web.URL.createObjectURL(blob);
        if (_rxAction == 'open') {
          web.window.open(url, '_blank');
        } else {
          final anchor =
          web.document.createElement('a') as web.HTMLAnchorElement;
          anchor.href = url;
          anchor.download = _rxFileName!;
          anchor.click();
        }
      }
      _rxChunks.clear();
      _rxFileName = null;
      ficheiroEmTransferencia = null;
      transferenciaProgresso = 0.0;
      notifyListeners();
    }
  }
  void _setStatus(String novoStatus, {required bool online}) {
    status = novoStatus;
    conectado = online;
    notifyListeners();
  }
  void encerrarSessao({bool manterEstadoBloqueio = false}) {
    _joinRetryTimer?.cancel();
    _limparPeerAtual();
    _mqtt?.disconnect();
    _mqtt = null;
    conectado = false;
    if (!manterEstadoBloqueio) {
      status = 'Sessão encerrada pelo utilizador';
    }
    notifyListeners();
  }
  @override
  void dispose() {
    encerrarSessao();
    super.dispose();
  }
}