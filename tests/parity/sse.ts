// Builders for the canned provider streams used by the parity scenarios.
export interface Reply {
  status?: number;
  headers?: Record<string, string>;
  /** Raw response body. */
  body: string;
  /** Keep the connection open after the body, until the client leaves. */
  hang?: boolean;
  /** Milliseconds before the answer starts. */
  delay?: number;
}

const data = (o: unknown, event?: string) =>
  `${event ? `event: ${event}\n` : ''}data: ${JSON.stringify(o)}\n\n`;

// ---- Chat Completions -------------------------------------------------------

const chunk = (o: object) =>
  data({ id: 'chatcmpl-1', object: 'chat.completion.chunk', created: 1, model: 'm1', ...o });

export const chat = {
  delta: (delta: object) => chunk({ choices: [{ index: 0, delta, finish_reason: null }] }),
  text: (content: string) => chat.delta({ role: 'assistant', content }),
  thinking: (reasoning_content: string) => chat.delta({ reasoning_content }),
  tool: (index: number, id: string, name: string, args: string) =>
    chat.delta({ tool_calls: [{ index, id, type: 'function', function: { name, arguments: args } }] }),
  args: (index: number, args: string) =>
    chat.delta({ tool_calls: [{ index, function: { arguments: args } }] }),
  end: (reason = 'stop') =>
    chunk({ choices: [{ index: 0, delta: {}, finish_reason: reason }] }) +
    chunk({
      choices: [],
      usage: { prompt_tokens: 10, completion_tokens: 2, total_tokens: 12, prompt_tokens_details: { cached_tokens: 4 } },
    }) +
    'data: [DONE]\n\n',
};

// ---- Anthropic Messages -----------------------------------------------------

export const messages = {
  start: () =>
    data(
      {
        type: 'message_start',
        message: {
          id: 'msg_1', type: 'message', role: 'assistant', model: 'claude-x', content: [],
          stop_reason: null, stop_sequence: null,
          usage: { input_tokens: 7, cache_read_input_tokens: 3, cache_creation_input_tokens: 2, output_tokens: 1 },
        },
      },
      'message_start',
    ),
  block: (index: number, start: object, deltas: object[]) =>
    data({ type: 'content_block_start', index, content_block: start }, 'content_block_start') +
    deltas.map((delta) => data({ type: 'content_block_delta', index, delta }, 'content_block_delta')).join('') +
    data({ type: 'content_block_stop', index }, 'content_block_stop'),
  text: (index: number, text: string) =>
    messages.block(index, { type: 'text', text: '' }, [{ type: 'text_delta', text }]),
  thinking: (index: number, thinking: string, signature: string) =>
    messages.block(index, { type: 'thinking', thinking: '', signature: '' }, [
      { type: 'thinking_delta', thinking },
      { type: 'signature_delta', signature },
    ]),
  redactedThinking: (index: number, data: string) =>
    messages.block(index, { type: 'redacted_thinking', data }, []),
  error: (type: string, message: string) =>
    data({ type: 'error', error: { type, message } }, 'error'),
  tool: (index: number, id: string, name: string, partial_json: string) =>
    messages.block(index, { type: 'tool_use', id, name, input: {} }, [{ type: 'input_json_delta', partial_json }]),
  end: (stop_reason = 'end_turn') =>
    data({ type: 'message_delta', delta: { stop_reason, stop_sequence: null }, usage: { output_tokens: 5 } }, 'message_delta') +
    data({ type: 'message_stop' }, 'message_stop'),
};

// ---- OpenAI Responses -------------------------------------------------------

const response = (o: object) => ({ id: 'resp_1', object: 'response', model: 'gpt-x', output: [], ...o });

export const responses = {
  start: () => data({ type: 'response.created', response: response({ status: 'in_progress' }) }, 'response.created'),
  text: (output_index: number, text: string) =>
    data({ type: 'response.output_item.added', output_index, item: { type: 'message', id: `item_${output_index}`, role: 'assistant', content: [] } }, 'response.output_item.added') +
    data({ type: 'response.output_text.delta', output_index, item_id: `item_${output_index}`, content_index: 0, delta: text }, 'response.output_text.delta') +
    data({ type: 'response.output_item.done', output_index, item: { type: 'message', id: `item_${output_index}`, role: 'assistant', content: [{ type: 'output_text', text }] } }, 'response.output_item.done'),
  reasoning: (output_index: number, text: string, encrypted_content: string) =>
    data({ type: 'response.output_item.added', output_index, item: { type: 'reasoning', id: `rs_${output_index}`, summary: [] } }, 'response.output_item.added') +
    data({ type: 'response.reasoning_summary_text.delta', output_index, item_id: `rs_${output_index}`, summary_index: 0, delta: text }, 'response.reasoning_summary_text.delta') +
    data({ type: 'response.output_item.done', output_index, item: { type: 'reasoning', id: `rs_${output_index}`, summary: [{ type: 'summary_text', text }], encrypted_content } }, 'response.output_item.done'),
  tool: (output_index: number, call_id: string, name: string, args: string) =>
    data({ type: 'response.output_item.added', output_index, item: { type: 'function_call', id: `fc_${output_index}`, call_id, name, arguments: '' } }, 'response.output_item.added') +
    data({ type: 'response.function_call_arguments.delta', output_index, item_id: `fc_${output_index}`, delta: args }, 'response.function_call_arguments.delta') +
    data({ type: 'response.output_item.done', output_index, item: { type: 'function_call', id: `fc_${output_index}`, call_id, name, arguments: args } }, 'response.output_item.done'),
  end: () =>
    data(
      { type: 'response.completed', response: response({ status: 'completed', usage: { input_tokens: 9, input_tokens_details: { cached_tokens: 2 }, output_tokens: 3, output_tokens_details: { reasoning_tokens: 1 }, total_tokens: 12 } }) },
      'response.completed',
    ),
};

// ---- Gemini -----------------------------------------------------------------

export const gemini = {
  parts: (parts: object[], finishReason?: string) =>
    data({
      candidates: [{ content: { role: 'model', parts }, index: 0, ...(finishReason ? { finishReason } : {}) }],
      modelVersion: 'gemini-x',
      usageMetadata: { promptTokenCount: 8, candidatesTokenCount: 3, totalTokenCount: 11 },
    }),
};
