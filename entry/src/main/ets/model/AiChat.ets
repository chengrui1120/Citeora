/** One AI conversation session attached to a literature record. */
export class AiChat {
  id: number = 0
  articleId: number = 0
  title: string = ''
  model: string = ''
  sourceId: string = ''
  createdAt: number = 0
  updatedAt: number = 0

  clone(): AiChat {
    const copy: AiChat = new AiChat()
    copy.id = this.id
    copy.articleId = this.articleId
    copy.title = this.title
    copy.model = this.model
    copy.sourceId = this.sourceId
    copy.createdAt = this.createdAt
    copy.updatedAt = this.updatedAt
    return copy
  }
}

/**
 * One message inside an AI chat session.
 * kind: 'summary' (one-shot summary) | 'round' (multi-round section) |
 * 'fold' (merged overall summary) | 'followup' (Q&A turn) |
 * 'error' (failed attempt, kept for the history view)
 */
export class AiMessage {
  id: number = 0
  chatId: number = 0
  role: string = 'assistant'
  kind: string = 'followup'
  content: string = ''
  promptTokens: number = 0
  completionTokens: number = 0
  createdAt: number = 0

  clone(): AiMessage {
    const copy: AiMessage = new AiMessage()
    copy.id = this.id
    copy.chatId = this.chatId
    copy.role = this.role
    copy.kind = this.kind
    copy.content = this.content
    copy.promptTokens = this.promptTokens
    copy.completionTokens = this.completionTokens
    copy.createdAt = this.createdAt
    return copy
  }
}
