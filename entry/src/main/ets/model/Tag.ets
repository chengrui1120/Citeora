export class Tag {
  static readonly palette: string[] = ['#306ADD', '#9157C5', '#13866C', '#C48219', '#DA6252', '#148AAB']
  id: number = 0
  name: string = ''
  color: number = 0
  count: number = 0

  clone(): Tag {
    const copy: Tag = new Tag()
    copy.id = this.id
    copy.name = this.name
    copy.color = this.color
    copy.count = this.count
    return copy
  }
}
