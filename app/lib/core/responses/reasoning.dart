/// Public Responses reasoning choices. Support is model-specific.
const kTextReasoningEffortChoices = ['none', 'minimal', 'low', 'medium', 'high', 'xhigh', 'max'];

/// Levels the account's model list gives for models not documented below.
final _listedEfforts = <String, List<String>>{};
void registerListedReasoningEfforts(Map<String, List<String>> efforts) => _listedEfforts
  ..clear()
  ..addAll(efforts);

/// Documented capabilities, shared by Settings and text request builders.
/// Unknown/custom IDs keep their provider defaults rather than receiving an
/// unverified parameter. The model ID itself is never changed.
/// Sources: https://developers.openai.com/api/docs/guides/reasoning
/// and https://developers.openai.com/api/docs/models (checked 2026-11-08).
List<String> reasoningEffortChoices(String model) {
  final id = model.trim().toLowerCase().replaceFirst(RegExp(r'-\d{4}-\d{2}-\d{2}$'), '');
  return switch (id) {
    'gpt-6-astra' || 'gpt-6.1-sol' => const ['low', 'medium', 'high', 'xhigh', 'max'],
    'gpt-6-sol' ||
    'gpt-6-luna' ||
    'gpt-6.1-terra' ||
    'gpt-5.6-sol' ||
    'gpt-5.6-terra' => const ['none', 'low', 'medium', 'high', 'xhigh', 'max'],
    'gpt-5.4' || 'gpt-5.5' => const ['none', 'low', 'medium', 'high', 'xhigh'],
    'gpt-5.1' => const ['none', 'low', 'medium', 'high'],
    'gpt-5' || 'gpt-5-mini' || 'gpt-5-nano' => const ['minimal', 'low', 'medium', 'high'],
    _ => _listedEfforts[id] ?? const [],
  };
}

/// Applies the user's text preference only where it is supported. A stale
/// unsupported selection is reported before sending a request, never silently
/// substituted.
Map<String, Object?>? textReasoning(String model, String? effort) {
  if (effort == null) return null;
  final choices = reasoningEffortChoices(model);
  if (choices.isEmpty) return null;
  if (!choices.contains(effort)) {
    // A listed-only model ran on provider defaults before its list arrived.
    if (identical(choices, _listedEfforts[model.trim().toLowerCase()])) return null;
    throw ArgumentError.value(effort, 'thinking level', '$model supports ${choices.join(', ')}');
  }
  return {'effort': effort};
}

/// The text model that does a job, with its thinking level (null: the
/// provider's default).
typedef WorkModel = ({String model, String? effort});

/// How the chat names a model and its thinking level.
String modelAndLevel(String model, String? effort) => effort == null ? model : '$model · reasoning $effort';

/// [effort] if [model] is known to support it. For work the app starts by
/// itself, where an unsupported level (for example after the usage guard
/// picked another model) must not stop the action.
String? supportedEffort(String model, String? effort) => reasoningEffortChoices(model).contains(effort) ? effort : null;
