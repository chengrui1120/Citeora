export class WorkspaceTab {
  id: string = ''
  type: string = ''
  label: string = ''
  articleId: number = 0
  url: string = ''
  icon: Resource = $r('sys.symbol.book')
  isCloseable: boolean = true

  static library(): WorkspaceTab {
    const tab: WorkspaceTab = new WorkspaceTab()
    tab.id = 'library'
    tab.type = 'library'
    tab.label = '我的文库'
    tab.icon = $r('sys.symbol.book')
    tab.isCloseable = false
    return tab
  }

  static unfiled(): WorkspaceTab {
    const tab: WorkspaceTab = new WorkspaceTab()
    tab.id = 'col_unfiled'
    tab.type = 'library'
    tab.label = '未分类'
    tab.icon = $r('sys.symbol.doc_text')
    tab.isCloseable = false
    return tab
  }

  static reading(): WorkspaceTab {
    const tab: WorkspaceTab = new WorkspaceTab()
    tab.id = 'col_reading'
    tab.type = 'library'
    tab.label = '最近阅读'
    tab.icon = $r('sys.symbol.book')
    tab.isCloseable = false
    return tab
  }

  static recent(): WorkspaceTab {
    const tab: WorkspaceTab = new WorkspaceTab()
    tab.id = 'col_recent'
    tab.type = 'library'
    tab.label = '最近添加'
    tab.icon = $r('sys.symbol.doc_text')
    tab.isCloseable = false
    return tab
  }

  static trash(): WorkspaceTab {
    const tab: WorkspaceTab = new WorkspaceTab()
    tab.id = 'col_trash'
    tab.type = 'library'
    tab.label = '回收站'
    tab.icon = $r('sys.symbol.trash')
    tab.isCloseable = false
    return tab
  }

  static subscription(): WorkspaceTab {
    const tab: WorkspaceTab = new WorkspaceTab()
    tab.id = 'subscriptions'
    tab.type = 'subscription'
    tab.label = '订阅'
    tab.icon = $r('sys.symbol.doc_text')
    tab.isCloseable = true
    return tab
  }

  static websites(): WorkspaceTab {
    const tab: WorkspaceTab = new WorkspaceTab()
    tab.id = 'root_websites'
    tab.type = 'websites'
    tab.label = 'Websites'
    tab.icon = $r('sys.symbol.doc_text')
    tab.isCloseable = true
    return tab
  }

  static collection(id: number, name: string): WorkspaceTab {
    const tab: WorkspaceTab = new WorkspaceTab()
    tab.id = 'col_' + id.toString()
    tab.type = 'collection'
    tab.label = name
    tab.icon = $r('sys.symbol.folder')
    tab.isCloseable = true
    return tab
  }

  static feed(id: number, name: string): WorkspaceTab {
    const tab: WorkspaceTab = new WorkspaceTab()
    tab.id = 'feed_' + id.toString()
    tab.type = 'feed'
    tab.label = name
    tab.icon = $r('sys.symbol.doc_text')
    tab.isCloseable = true
    return tab
  }

  static pdf(articleId: number, title: string): WorkspaceTab {
    const tab: WorkspaceTab = new WorkspaceTab()
    tab.id = 'pdf_' + articleId.toString()
    tab.type = 'pdf'
    tab.label = title
    tab.articleId = articleId
    tab.icon = $r('sys.symbol.doc_text')
    tab.isCloseable = true
    return tab
  }

  static website(id: number, name: string, url: string): WorkspaceTab {
    const tab: WorkspaceTab = new WorkspaceTab()
    tab.id = 'website_' + id.toString()
    tab.type = 'website'
    tab.label = name
    tab.url = url
    tab.icon = $r('sys.symbol.doc_text')
    tab.isCloseable = true
    return tab
  }

  static fromJson(json: string): WorkspaceTab {
    const obj: Record<string, Object> = JSON.parse(json) as Record<string, Object>
    const tab: WorkspaceTab = new WorkspaceTab()
    tab.id = (obj['id'] ?? '') as string
    tab.type = (obj['type'] ?? '') as string
    tab.label = (obj['label'] ?? '') as string
    tab.articleId = (obj['articleId'] ?? 0) as number
    tab.url = (obj['url'] ?? '') as string
    tab.isCloseable = (obj['isCloseable'] ?? true) as boolean
    return tab
  }

  toJson(): string {
    const obj: Record<string, string | number | boolean> = {
      'id': this.id,
      'type': this.type,
      'label': this.label,
      'articleId': this.articleId,
      'url': this.url,
      'isCloseable': this.isCloseable,
    }
    return JSON.stringify(obj)
  }
}
