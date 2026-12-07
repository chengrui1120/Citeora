export class Tag {
  id: number = 0
  name: string = ''

  clone(): Tag {
    const copy: Tag = new Tag()
    copy.id = this.id
    copy.name = this.name
    return copy
  }
}
