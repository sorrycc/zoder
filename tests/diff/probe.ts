// Talks to `diff-probe`: one JSON line per question and answer.
export class Probe {
  private child;
  private reader;
  private buffer = '';

  constructor(binary: string) {
    this.child = Bun.spawn([binary], { stdin: 'pipe', stdout: 'pipe', stderr: 'inherit' });
    this.reader = this.child.stdout.getReader();
  }

  async ask(request: object): Promise<any> {
    this.child.stdin.write(JSON.stringify(request) + '\n');
    this.child.stdin.flush();
    const decoder = new TextDecoder();
    const parts: string[] = [this.buffer];
    while (!parts[parts.length - 1].includes('\n')) {
      const { value, done } = await this.reader.read();
      if (done) throw new Error(`diff-probe ended at ${JSON.stringify(request)}`);
      parts.push(decoder.decode(value, { stream: true }));
    }
    const text = parts.join('');
    const end = text.indexOf('\n');
    this.buffer = text.slice(end + 1);
    return JSON.parse(text.slice(0, end));
  }

  close() {
    this.child.stdin.end();
  }
}
