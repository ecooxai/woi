import 'package:flutter_test/flutter_test.dart';
import 'package:woi/core/prompts.dart';

void main() {
  test('the action rules replace the delegate-first rules and fit who may act', () {
    final fast = '${kLiveFastInstructions.trim()}\nBe brief.';
    final both = withLiveActions(fast, textModel: true, textModelActs: true);
    expect(both, startsWith(kLiveActionInstructions.trim()));
    expect(both, allOf(contains('Delegate instead when'), endsWith('Be brief.')));
    expect(both, isNot(contains(kLiveFastInstructions.trim())));
    final only = withLiveActions(fast, textModel: true, textModelActs: false);
    expect(only, contains(kLiveActionOnlyInstructions.trim()));
    expect(only, isNot(contains('can click and type. Delegate')));
    final alone = withLiveActions(
      '${kLiveAloneInstructions.trim()}\nBe brief.',
      textModel: false,
      textModelActs: false,
    );
    expect(alone, allOf(contains(kLiveActionAloneInstructions.trim()), isNot(contains(kLiveAloneInstructions.trim()))));
  });
}
