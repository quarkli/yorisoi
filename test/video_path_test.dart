import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart';
import 'package:yorisoi/video_call.dart';

void main() {
  test('the selected ICE route is read from the transport report', () {
    StatsReport report(String id, String type, Map<String, dynamic> values) =>
        StatsReport(id, type, 0, values);
    final reports = [
      report('T', 'transport', {'selectedCandidatePairId': 'P2'}),
      report('P1', 'candidate-pair', {'state': 'failed', 'localCandidateId': 'L1', 'remoteCandidateId': 'R1'}),
      report('P2', 'candidate-pair', {'state': 'succeeded', 'localCandidateId': 'L2', 'remoteCandidateId': 'R2'}),
      report('L1', 'local-candidate', {'candidateType': 'host'}),
      report('R1', 'remote-candidate', {'candidateType': 'host'}),
      report('L2', 'local-candidate', {'candidateType': 'srflx'}),
      report('R2', 'remote-candidate', {'candidateType': 'relay'}),
    ];
    expect(selectedCandidatePath(reports), 'srflx-relay');
    expect(selectedCandidatePath([
      report('P', 'candidate-pair', {'state': 'succeeded', 'nominated': true,
        'localCandidateId': 'L', 'remoteCandidateId': 'R'}),
      report('L', 'local-candidate', {'candidateType': 'host'}),
      report('R', 'remote-candidate', {'candidateType': 'prflx'}),
    ]), 'host-prflx');
    expect(selectedCandidatePath([report('T', 'transport', {})]), isNull);
  });

  test('relay candidates are sent first, keeping arrival order otherwise', () {
    Map<String, dynamic> c(String type, int n) => {'candidate': 'candidate:$n 1 udp 1 192.0.2.$n 1 typ $type'};
    final pending = [c('host', 1), c('srflx', 2), c('host', 3), c('relay', 4), c('relay', 5)];
    prioritizeCallIce(pending);
    expect(pending.map((e) => (e['candidate'] as String).split(':')[1].split(' ').first),
        ['4', '5', '2', '1', '3']);
  });
}
