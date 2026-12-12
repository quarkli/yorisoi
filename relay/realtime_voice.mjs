const baseUrl = 'https://api.openai.com/v1/realtime/calls';

export function createRealtimeVoice(apiKey, { model = 'gpt-realtime-mini', fetcher = fetch } = {}) {
  const headers = { Authorization: 'Bearer ' + apiKey };
  return {
    async start(mode, offer) {
      const instructions = [
        '你是「我在」的語音關懷助理。請用台灣繁體中文，慢慢說，每次只問一個簡短問題。',
        '等對方說完再答。若對方沒有聽懂，換句話慢慢再說一次。',
        mode === 'help'
          ? '請先問：「需要什麼幫忙？要聯絡家人嗎？」'
          : '請先問：「你好，我在。想問什麼呢？」',
        '你無法替使用者打電話、傳送訊息或操作平板。請勿聲稱已經通知任何人。',
        '若情況緊急，請使用者向身邊的人求助或聯絡當地緊急服務。',
        '當使用者說「沒事，再見」或明確要結束時，使用 end_conversation。',
      ].join('\n');
      const session = {
        type: 'realtime',
        model,
        instructions,
        audio: {
          input: { turn_detection: { type: 'semantic_vad', eagerness: 'low' } },
          output: { voice: 'marin', speed: 0.85 },
        },
        tools: [{
          type: 'function',
          name: 'end_conversation',
          description: 'End the voice session after the user asks to finish.',
          parameters: { type: 'object', properties: {}, additionalProperties: false },
        }],
      };
      const form = new FormData();
      form.set('sdp', offer);
      form.set('session', JSON.stringify(session));
      const result = await fetcher(baseUrl, {
        method: 'POST', headers, body: form, signal: AbortSignal.timeout(12000),
      });
      if (!result.ok) throw new Error('Realtime session rejected');
      const answer = await result.text();
      const callId = /\/calls\/(rtc_[A-Za-z0-9_-]+)$/.exec(result.headers.get('location') ?? '')?.[1];
      if (!answer.startsWith('v=0')) throw new Error('Invalid Realtime SDP answer');
      return { answer, callId };
    },
    async stop(callId) {
      if (!callId) return;
      await fetcher(baseUrl + '/' + encodeURIComponent(callId) + '/hangup', {
        method: 'POST', headers, signal: AbortSignal.timeout(6000),
      });
    },
  };
}
