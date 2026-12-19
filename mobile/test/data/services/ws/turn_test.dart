import 'package:flutter_test/flutter_test.dart';
import 'package:muxagent/data/services/ws/direct_peer.dart';

void main() {
  test('TURN is optional and tried only after both direct paths', () {
    expect(iceAttempts(false), ['lan', 'webrtc']);
    expect(iceAttempts(true), ['lan', 'webrtc', 'turn']);
    const host = 'relay.example.org';
    expect(iceServersFor(mode: 'lan', turnHost: host), isEmpty);
    expect(iceServersFor(mode: 'webrtc', turnHost: host), [
      {'urls': 'stun:relay.example.org:3478'},
    ]);
    expect(() => iceServersFor(mode: 'turn', turnHost: host), throwsStateError);
    expect(iceServersFor(mode: 'turn', turnHost: host, credentials: {
      'username': 'user',
      'credential': 'temporary',
      'urls': 'turn:other.example.org',
    }).last, {
      'urls': 'turn:relay.example.org:3478?transport=udp',
      'username': 'user',
      'credential': 'temporary',
    });
  });
}
