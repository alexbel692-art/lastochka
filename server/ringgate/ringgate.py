"""Фильтр уведомлений iPhone перед шлюзом Sygnal: звонки — через CallKit, сообщения — как обычно.

Звонки в Ласточке зашифрованы, и сервер Matrix не отличает приглашение в звонок от сообщения. Поэтому
звонящая Ласточка перед приглашением отправляет незашифрованную метку app.lastochka.call.ring
(mobile/lib/calls/ring.dart), а iPhone регистрирует на сервере Matrix два «получателя уведомлений»
с адресом этого фильтра:

  • app.lastochka.ios.voip — VoIP-уведомления (PushKit). Сервер присылает сюда каждое событие с типом
    и именем отправителя; дальше уходят ТОЛЬКО метки звонков — с именем звонящего и «видео/голос».
    Apple требует на каждое VoIP-уведомление показывать звонок, поэтому лишнего сюда пропускать нельзя.
  • app.lastochka.ios — обычные уведомления «Новое сообщение» (без текста, только номер события).
    Уведомления в чате, где только что начался звонок, 90 секунд придерживаются: иначе поверх экрана
    звонка сыпались бы «Новое сообщение» — на саму метку, приглашение, данные соединения и отбой.

Остальные получатели пересылаются в Sygnal без изменений. Фильтр ничего не хранит на диске и не пишет
в журнал имён и номеров событий.
"""
import json
import os
import threading
import time
import urllib.error
import urllib.request
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

SYGNAL = os.environ.get('SYGNAL_URL', 'http://sygnal:5000/_matrix/push/v1/notify')
PORT = int(os.environ.get('PORT', '5001'))
RING = 'app.lastochka.call.ring'
VOIP_APP = 'app.lastochka.ios.voip'
ALERT_APP = 'app.lastochka.ios'
HOLD = 90  # секунд после метки звонка — уведомления о сообщениях в этом чате придерживаются
WAIT = 1.5  # секунд ждать метку: уведомления двум получателям сервер отправляет одновременно

_rings = {}
# тип события по номеру: его сообщает уведомление для VoIP-получателя (там формат полный), а уведомление
# о сообщении (event_id_only) приходит без типа. Как только тип известен и это не звонок — ждать нечего.
_types = {}
TYPES_KEEP = 30  # секунд помнить тип события
_lock = threading.Lock()


def _rung(room):
    with _lock:
        t = _rings.get(room)
    return t is not None and time.time() - t < HOLD


def _mark(room):
    now = time.time()
    with _lock:
        _rings[room] = now
        for r in [r for r, t in _rings.items() if now - t > HOLD]:
            del _rings[r]


def _note_type(event_id, typ):
    now = time.time()
    with _lock:
        _types[event_id] = now, typ
        if len(_types) > 2000:
            for k in [k for k, (t, _) in _types.items() if now - t > TYPES_KEEP]:
                del _types[k]


def _type_of(event_id):
    with _lock:
        v = _types.get(event_id)
    return v[1] if v else None


def _forward(n):
    req = urllib.request.Request(SYGNAL, json.dumps({'notification': n}).encode(),
                                 {'Content-Type': 'application/json'})
    with urllib.request.urlopen(req, timeout=20) as r:
        return json.load(r).get('rejected', [])


def handle(n):
    """Возвращает отклонённые ключи устройств (сервер Matrix удалит этих получателей)."""
    typ = n.get('type')
    room = n.get('room_id') or ''
    devices = n.get('devices') or []
    voip = [d for d in devices if d.get('app_id') == VOIP_APP]
    alert = [d for d in devices if d.get('app_id') == ALERT_APP]
    other = [d for d in devices if d.get('app_id') not in (VOIP_APP, ALERT_APP)]
    rejected = []
    event_id = n.get('event_id') or ''
    if typ and event_id:
        _note_type(event_id, typ)
    if typ == RING and room:
        _mark(room)
    if voip and typ == RING and room:
        content = n.get('content') if isinstance(n.get('content'), dict) else {}
        caller = str(n.get('sender_display_name') or n.get('sender') or '')[:64]
        payload = {'caller': caller, 'video': bool(content.get('video'))}
        rejected += _forward({
            'event_id': n.get('event_id'),
            'room_id': room,
            'prio': 'high',
            'devices': [{
                'app_id': d['app_id'],
                'pushkey': d['pushkey'],
                'pushkey_ts': d.get('pushkey_ts', 0),
                'data': {'format': 'event_id_only', 'default_payload': payload},
            } for d in voip],
        })
        print('ring -> voip', len(voip), flush=True)
    if alert:
        # формат event_id_only: тип события неизвестен — ждём, пока его сообщит уведомление для VoIP
        # (обычно через миллисекунды) или пока в чате не появится метка звонка; не дольше WAIT
        deadline = time.time() + WAIT
        while room and not _rung(room) and time.time() < deadline:
            known = _type_of(event_id) if event_id else None
            if known is not None and known != RING:
                break  # обычное сообщение — отправляем сразу
            time.sleep(0.02)
        if room and _rung(room):
            print('alert held (call)', flush=True)
        else:
            rejected += _forward({**n, 'devices': alert})
    if other:
        rejected += _forward({**n, 'devices': other})
    return rejected


class Handler(BaseHTTPRequestHandler):
    def _reply(self, code, obj):
        body = json.dumps(obj).encode()
        self.send_response(code)
        self.send_header('Content-Type', 'application/json')
        self.send_header('Content-Length', str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def do_GET(self):
        self._reply(200, {'ok': True} if self.path == '/health' else {})

    def do_POST(self):
        try:
            size = int(self.headers.get('Content-Length') or 0)
            if size > 256 * 1024:
                return self._reply(413, {'error': 'too large'})
            n = json.loads(self.rfile.read(size) or b'{}').get('notification') or {}
        except (ValueError, AttributeError):
            return self._reply(400, {'error': 'bad json'})
        try:
            self._reply(200, {'rejected': handle(n)})
        except (urllib.error.URLError, OSError, ValueError) as e:
            # шлюз недоступен — сервер Matrix повторит позже
            print('sygnal error:', type(e).__name__, flush=True)
            self._reply(502, {'error': 'gateway unavailable'})

    def log_message(self, *args):
        pass  # без журнала запросов: в нём были бы адреса и время


if __name__ == '__main__':
    print('ringgate on', PORT, flush=True)
    ThreadingHTTPServer(('0.0.0.0', PORT), Handler).serve_forever()
