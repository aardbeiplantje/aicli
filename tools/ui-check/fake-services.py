#!/usr/bin/env python3
# Fake services for the browser checks (no model, no GPU): an OpenAI compatible chat that asks for
# the generate_image tool for each new message of the user, and answers in text after a tool result, and an
# image service (AI_IMAGE_URL) that
# answers with a 256 x 256 picture, a gradient, as PNG. Both are for the files check (files.js).
#   python3 tools/ui-check/fake-services.py LLM_PORT IMAGE_PORT [AUDIO_PORT [ASR_PORT]]
# and a speech recognizer (AI_ASR_URL, the mic: speech.js) at ASR_PORT (8783): its model list and the text
# "fake words from MODEL" for each recording.
# and an audio service (AI_AUDIO_URL, the generate_audio tool) that makes a short WAV clip as a job (POST /v1/audio/jobs,
# its state, then its WAV at .../content, as the service has them). Point the
# server at them with start-server.sh (AICLI_CHECK_LLM, AICLI_CHECK_IMAGE, AICLI_CHECK_AUDIO).
import base64, json, math, os, struct, sys, threading, time, zlib
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer


# the code of the "diffdemo" message: the first version, then the second (one line changed)
DEMO = [0]
FAILNEXT = [False]
DEMO_V1 = "my $total = 0;\n# add the numbers\nfor my $n (1 .. 3) { $total += $n }\nprint \"total: $total\\n\";\n"
DEMO_V2 = DEMO_V1.replace("1 .. 3", "1 .. 10")

def question_of(messages):
    # the last thing the user asked: a user message that is not a job's result (those are the server's)
    for m in reversed(messages):
        content = m.get('content') or ''
        if isinstance(content, list):
            content = ' '.join(part.get('text', '') for part in content if isinstance(part, dict))
        if m.get('role') == 'user' and not str(content).startswith('[job '):
            return str(content)
    return ''

def png_noise(w, h):
    # a PNG of random pixels: zlib cannot make it small (about 3.6 MB at 1100 x 1100)
    import os
    rows = b''.join(b'\x00' + os.urandom(w * 3) for _ in range(h))

    def chunk(kind, data):
        return struct.pack('>I', len(data)) + kind + data + struct.pack('>I', zlib.crc32(kind + data) & 0xffffffff)

    return (b'\x89PNG\r\n\x1a\n' + chunk(b'IHDR', struct.pack('>IIBBBBB', w, h, 8, 2, 0, 0, 0))
            + chunk(b'IDAT', zlib.compress(rows, 1)) + chunk(b'IEND', b''))


def png(w, h, blue=160):
    rows = []
    for y in range(h):
        row = bytearray([0])  # the filter byte of the row
        for x in range(w):
            row += bytes((x * 255 // (w - 1), y * 255 // (h - 1), blue))
        rows.append(bytes(row))

    def chunk(kind, data):
        return struct.pack('>I', len(data)) + kind + data + struct.pack('>I', zlib.crc32(kind + data) & 0xffffffff)

    return (b'\x89PNG\r\n\x1a\n' + chunk(b'IHDR', struct.pack('>IIBBBBB', w, h, 8, 2, 0, 0, 0))
            + chunk(b'IDAT', zlib.compress(b''.join(rows))) + chunk(b'IEND', b''))


def wav(seconds=1, rate=8000):
    # a 440 Hz tone, 16 bit mono
    n = int(seconds * rate)
    pcm = b''.join(struct.pack('<h', int(12000 * math.sin(2 * math.pi * 440 * i / rate))) for i in range(n))
    fmt = struct.pack('<HHIIHH', 1, 1, rate, rate * 2, 2, 16)
    body = b'WAVE' + b'fmt ' + struct.pack('<I', len(fmt)) + fmt + b'data' + struct.pack('<I', len(pcm)) + pcm
    return b'RIFF' + struct.pack('<I', len(body)) + body


def send(handler, code, ctype, body):
    handler.send_response(code)
    handler.send_header('Content-Type', ctype)
    handler.send_header('Content-Length', str(len(body)))
    handler.end_headers()
    handler.wfile.write(body)


class Llm(BaseHTTPRequestHandler):
    def do_GET(self):  # the model list: a text model, and a vision model (its capabilities say so)
        models = [{'id': 'fake-model', 'capabilities': ['completion', 'tools']}]
        if not os.environ.get('FAKE_NO_VISION'):  # FAKE_NO_VISION=1: a server with no vision model, as the rocm server has now
            models.append({'id': 'fake-vision', 'capabilities': ['completion', 'vision']})
        send(self, 200, 'application/json', json.dumps({'data': models}).encode())

    def do_POST(self):
        body = json.loads(self.rfile.read(int(self.headers.get('Content-Length', 0))) or b'{}')
        messages = body.get('messages', [])
        events = []
        # a message with a picture has its text as a part of a list
        last_user = next((m.get('content') or '' for m in reversed(messages) if m.get('role') == 'user'), '')
        if isinstance(last_user, list):
            last_user = ' '.join(part.get('text', '') for part in last_user if isinstance(part, dict))
        if 'describe' in last_user:
            # "describe": the answer says how many pictures the request carries, and which model got it
            n = sum(1 for m in messages if isinstance(m.get('content'), list)
                    for part in m['content'] if part.get('type') == 'image_url')
            text = 'I see %d picture(s), answered by %s.' % (n, body.get('model'))
            send(self, 200, 'text/event-stream', ('data: %s\n\ndata: [DONE]\n\n' % json.dumps(
                {'choices': [{'delta': {'content': text}, 'finish_reason': 'stop'}]})).encode())
            return
        if 'failnext' in last_user and not FAILNEXT[0]:
            # "failnext": the first request for such a message fails (a server error); the next one, the restart, answers
            FAILNEXT[0] = True
            send(self, 500, 'application/json', b'{"error":{"message":"fake server: overloaded, try again later"}}')
            return
        if 'slow' in last_user:
            # "slow" in the message: a long answer streamed word by word, a second apart (for a cancel); "late"
            # waits five seconds before the first word
            self.send_response(200)
            self.send_header('Content-Type', 'text/event-stream')
            self.end_headers()
            try:
                time.sleep(5 if 'late' in last_user else 0)
                for n in range(60):
                    # "think" in the message: the model reasons and does not answer (a stop during the thinking)
                    delta = {'reasoning_content': 'pondering %d ' % n} if 'think' in last_user else {'content': 'word%d ' % n}
                    chunk = {'choices': [{'delta': delta}]}
                    self.wfile.write(('data: %s\n\n' % json.dumps(chunk)).encode())
                    self.wfile.flush()
                    time.sleep(1)
                self.wfile.write(b'data: [DONE]\n\n')
            except (BrokenPipeError, ConnectionResetError):
                pass
            return
        # a tool call for each new message of the user (a message after a tool result is answered in text)
        if body.get('tools') and messages and messages[-1].get('role') != 'tool' and 'sound' in next(
                (m.get('content') or '' for m in reversed(messages) if m.get('role') == 'user'), ''):
            # "sound" in the message: one call of generate_audio
            args = {'prompt': 'waves', 'output': 'clip.wav', 'seconds': '1'}
            events.append({'choices': [{'delta': {'tool_calls': [{'index': 0, 'id': 'call_sound', 'type': 'function',
                'function': {'name': 'generate_audio', 'arguments': json.dumps(args)}}]}}]})
            events.append({'choices': [{'delta': {}, 'finish_reason': 'tool_calls'}]})
        elif body.get('tools') and messages and messages[-1].get('role') != 'tool' and 'sleep' in next(
                (m.get('content') or '' for m in reversed(messages) if m.get('role') == 'user'), ''):
            # "sleep" in the message: a bash call that takes a while (for a stop during a tool call)
            args = {'code': 'echo started; sleep 25; echo done'}
            if 'sleeptext' in last_user:
                # "sleeptext": the model says something first, then calls the tool
                events.append({'choices': [{'delta': {'content': 'Let me run it, it takes a while.'}}]})
            events.append({'choices': [{'delta': {'tool_calls': [{'index': 0, 'id': 'call_sleep', 'type': 'function',
                'function': {'name': 'bash', 'arguments': json.dumps(args)}}]}}]})
            events.append({'choices': [{'delta': {}, 'finish_reason': 'tool_calls'}]})
        elif body.get('tools') and messages and messages[-1].get('role') != 'tool' and 'diffdemo' in next(
                (m.get('content') or '' for m in reversed(messages) if m.get('role') == 'user'), ''):
            # "diffdemo": a write of demo.pl, the first version, then the second (a diff of the change): the page shows the file in its code colours, then the diff
            DEMO[0] += 1
            content = DEMO_V1 if DEMO[0] % 2 else DEMO_V2
            args = {'path': 'demo.pl', 'content': content}
            events.append({'choices': [{'delta': {'tool_calls': [{'index': 0, 'id': 'call_demo_%d' % DEMO[0], 'type': 'function',
                'function': {'name': 'write', 'arguments': json.dumps(args)}}]}}]})
            events.append({'choices': [{'delta': {}, 'finish_reason': 'tool_calls'}]})
        elif body.get('tools') and messages and messages[-1].get('role') != 'tool' and 'copy' in next(
                (m.get('content') or '' for m in reversed(messages) if m.get('role') == 'user'), ''):
            # "copy" in the message: a bash call that makes a picture (no image tool, the way a model may do it)
            args = {'code': 'cp live.png copy.png'}
            events.append({'choices': [{'delta': {'tool_calls': [{'index': 0, 'id': 'call_copy', 'type': 'function',
                'function': {'name': 'bash', 'arguments': json.dumps(args)}}]}}]})
            events.append({'choices': [{'delta': {}, 'finish_reason': 'tool_calls'}]})
        elif body.get('tools') and 'inspect' in question_of(messages) and any(
                'wrote live.png' in str(m.get('content') or '') for m in messages) and not any(
                c.get('function', {}).get('name') == 'image' for m in messages if m.get('role') == 'assistant'
                for c in (m.get('tool_calls') or [])):
            # "inspect" in the question: once the picture is there (its job's result says so), the image tool looks at it,
            # as a model does to describe what was made (a picture message after the result, the way the server keeps it)
            args = {'path': 'live.png'}
            events.append({'choices': [{'delta': {'tool_calls': [{'index': 0, 'id': 'call_inspect', 'type': 'function',
                'function': {'name': 'image', 'arguments': json.dumps(args)}}]}}]})
            events.append({'choices': [{'delta': {}, 'finish_reason': 'tool_calls'}]})
        elif body.get('tools') and messages and messages[-1].get('role') != 'tool' and '[job ' not in last_user:
            # (a message that tells the result of a job is not a question: the model answers it in text)
            # "two" in the message asks for two pictures in one answer: both calls at index 0, as some
            # servers send them, with an id each
            last = next((m.get('content') or '' for m in reversed(messages) if m.get('role') == 'user'), '')
            n = 1 + sum(1 for m in messages if m.get('role') == 'tool')
            if 'two' in last:
                outputs = ['pair-1.png', 'pair-2.png']
            else:
                outputs = ['live.png']
            calls = []
            for k, output in enumerate(outputs):
                args = {'prompt': 'huge cube' if 'huge' in last else 'big cube' if 'bigpicture' in last else 'a cube', 'output': output, 'size': '256x256', 'steps': '2'}
                calls.append({'index': 0, 'id': 'call_%d_%d' % (n, k), 'type': 'function',
                              'function': {'name': 'generate_image', 'arguments': json.dumps(args)}})
            for c in calls:
                events.append({'choices': [{'delta': {'tool_calls': [c]}}]})
            events.append({'choices': [{'delta': {}, 'finish_reason': 'tool_calls'}]})
        else:
            events.append({'choices': [{'delta': {'content': 'Here is the picture.'}}]})
            events.append({'choices': [{'delta': {}, 'finish_reason': 'stop'}]})
        out = ''.join('data: %s\n\n' % json.dumps(e) for e in events) + 'data: [DONE]\n\n'
        send(self, 200, 'text/event-stream', out.encode())

    def log_message(self, *a):
        pass


class Audio(BaseHTTPRequestHandler):
    # the clip is a job (POST /v1/audio/jobs, as the service has it): its first state is in progress, the next one completed,
    # and its WAV is at .../content
    jobs = {}   # id -> the state asks it has had
    count = 0

    def do_POST(self):
        self.rfile.read(int(self.headers.get('Content-Length', 0)))
        if self.path.split('?')[0].rstrip('/').endswith('/v1/audio/jobs'):
            Audio.count += 1
            jid = 'aud_fake_%d' % Audio.count
            Audio.jobs[jid] = 0
            send(self, 202, 'application/json', json.dumps({'object': 'audio.job', 'id': jid, 'status': 'queued'}).encode())
            return
        send(self, 200, 'audio/wav', wav(1))

    def do_GET(self):
        path = self.path.split('?')[0].rstrip('/')
        if '/v1/audio/jobs/' not in path:
            send(self, 404, 'application/json', b'{"error":{"message":"not found"}}')
            return
        rest = path.split('/v1/audio/jobs/', 1)[1]
        if rest.endswith('/content'):
            send(self, 200, 'audio/wav', wav(1))
            return
        Audio.jobs[rest] = Audio.jobs.get(rest, 0) + 1
        if Audio.jobs[rest] == 1:
            state = {'object': 'audio.job', 'id': rest, 'status': 'in_progress',
                     'progress': {'step': 1, 'steps': 2, 'stage': 'steps', 'percent': 50}}
        else:
            state = {'object': 'audio.job', 'id': rest, 'status': 'completed'}
        send(self, 200, 'application/json', json.dumps(state).encode())

    def log_message(self, *a):
        pass


class Asr(BaseHTTPRequestHandler):
    # the speech recognizer (AI_ASR_URL, the mic): its list (GET /v1/models: the two models that transcribe, and a chat
    # model), and for a recording (POST, the endpoint) the text "fake words from MODEL", the model the request named, so a
    # check sees which model answered. Any answer to a GET of the endpoint itself means it is there (405 here).
    def do_GET(self):
        path = self.path.split('?')[0].rstrip('/')
        if path.endswith('/v1/models'):
            models = [{'id': 'whisper-v3:turbo', 'kind': 'transcription'}, {'id': 'parakeet-v3', 'kind': 'transcription'},
                      {'id': 'fake-chat', 'kind': 'chat'}]
            send(self, 200, 'application/json', json.dumps({'object': 'list', 'data': models}).encode())
            return
        send(self, 405, 'application/json', b'{"error":"use POST"}')

    def do_POST(self):
        body = self.rfile.read(int(self.headers.get('Content-Length', 0)))
        marker = b'name="model"\r\n\r\n'
        at = body.find(marker)
        model = body[at + len(marker):].split(b'\r\n', 1)[0].decode('utf-8', 'replace') if at >= 0 else 'none'
        # the language the request named ("in LANG"; no language field: "in auto", the recognizer detects it)
        marker = b'name="language"\r\n\r\n'
        at = body.find(marker)
        lang = body[at + len(marker):].split(b'\r\n', 1)[0].decode('utf-8', 'replace') if at >= 0 else 'auto'
        send(self, 200, 'application/json', json.dumps({'text': 'fake words from %s in %s' % (model, lang)}).encode())

    def log_message(self, *a):
        pass


class Image(BaseHTTPRequestHandler):
    count = 0  # each picture has its own blue, so two pictures can be told apart

    def do_POST(self):
        request = self.rfile.read(int(self.headers.get('Content-Length', 0)))
        if b'big cube' in request:
            time.sleep(25)  # a picture that takes a while (a stop during the tool call)
        Image.count += 1
        if b'huge' in request:
            # "huge": a picture of about 4 MB (noise, not compressible), as a real model's 1024 x 1024 one is, made in 25 s
            time.sleep(25)
            picture = png_noise(1100, 1100)
        else:
            picture = png(256, 256, 40 + (Image.count * 50) % 200)
        reply = {'data': [{'b64_json': base64.b64encode(picture).decode()}]}
        send(self, 200, 'application/json', json.dumps(reply).encode())

    def log_message(self, *a):
        pass


def serve(port, handler):
    ThreadingHTTPServer(('127.0.0.1', port), handler).serve_forever()


if __name__ == '__main__':
    llm_port, image_port = int(sys.argv[1]), int(sys.argv[2])
    audio_port = int(sys.argv[3]) if len(sys.argv) > 3 else 8782
    asr_port = int(sys.argv[4]) if len(sys.argv) > 4 else 8783
    threading.Thread(target=serve, args=(image_port, Image), daemon=True).start()
    threading.Thread(target=serve, args=(audio_port, Audio), daemon=True).start()
    threading.Thread(target=serve, args=(asr_port, Asr), daemon=True).start()
    serve(llm_port, Llm)
