/** One browser tab inside the websites workspace context.
 * `alive`/`lastUsedAt` are runtime keep-alive state and are NOT serialized. */
export class BrowserTab {
  id: string = ''
  url: string = ''
  title: string = ''
  alive: boolean = true
  lastUsedAt: number = 0

  /** Start-page tab: empty URL, renders the address-input landing body. */
  static blank(id: string): BrowserTab {
    const tab: BrowserTab = new BrowserTab()
    tab.id = id
    tab.url = ''
    tab.title = ''
    tab.alive = true
    tab.lastUsedAt = Date.now()
    return tab
  }

  static fromUrl(id: string, url: string, title: string): BrowserTab {
    const tab: BrowserTab = new BrowserTab()
    tab.id = id
    tab.url = url
    tab.title = title.length > 0 ? title : url
    tab.alive = true
    tab.lastUsedAt = Date.now()
    return tab
  }

  static fromJson(json: string): BrowserTab {
    const obj: Record<string, Object> = JSON.parse(json) as Record<string, Object>
    const tab: BrowserTab = new BrowserTab()
    tab.id = (obj['id'] ?? '') as string
    tab.url = (obj['url'] ?? '') as string
    tab.title = (obj['title'] ?? '') as string
    return tab
  }

  toJson(): string {
    const obj: Record<string, string> = {
      'id': this.id,
      'url': this.url,
      'title': this.title,
    }
    return JSON.stringify(obj)
  }
}
