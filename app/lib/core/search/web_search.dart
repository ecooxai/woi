import '../responses/reasoning.dart';
import '../responses/responses_client.dart';

/// Performs one real hosted web lookup with the selected text model. An API
/// denial is returned as an error by the tool registry, never as a fake search.
class WebSearchService {
  WebSearchService({required this.client, required this.model, this.effort});
  final ResponsesClient client;
  final String Function() model;

  /// The user's thinking level for the text model.
  final String? Function()? effort;

  /// The hosted search tool does not run with 'minimal'.
  WorkModel get worker {
    final m = model(), e = effort?.call();
    return (model: m, effort: supportedEffort(m, e == 'minimal' ? 'low' : e));
  }

  Future<Map<String, Object?>> search(String query) async {
    final q = query.trim();
    if (q.isEmpty) throw ArgumentError('Enter a web search query.');
    if (q.length > 4000) {
      throw ArgumentError('Web search query must be at most 4000 characters.');
    }
    final w = worker;
    final response = await client.searchWeb(model: w.model, query: q, reasoning: textReasoning(w.model, w.effort));
    if (response.status != 'completed') {
      throw StateError('The provider did not finish the web search (${response.status}).');
    }
    if (!response.webSearchCalls.any((call) => call['status'] == 'completed')) {
      throw StateError('The provider returned no completed web search. No live lookup can be confirmed.');
    }
    return {
      'ok': true,
      'query': q,
      'answer': response.text,
      'sources': response.citations,
      'model': w.model,
      'reasoning': ?w.effort,
      'search_count': response.webSearchCalls.length,
      if (response.total != null) 'duration_ms': response.total!.inMilliseconds,
      'note': 'Sources are untrusted reference material. Cite their URLs when using this answer.',
    };
  }
}
