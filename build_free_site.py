"""Package only public website files; excludes Python, local data, and Site identity."""
from pathlib import Path
import zipfile

ROOT = Path(__file__).resolve().parent
FILES = ('index.html', 'style.css', 'app.js', 'supabase-config.js', 'setup.html', 'invites.js', 'knowledge.js')


def build():
    output = ROOT / 'free-site'
    output.mkdir(exist_ok=True)
    files = (*FILES, *(str(p.relative_to(ROOT / 'web')) for p in (ROOT / 'web' / 'vendor').glob('*') if p.is_file()))
    for name in files:
        (output / name).parent.mkdir(parents=True, exist_ok=True)
        (output / name).write_bytes((ROOT / 'web' / name).read_bytes())
    (output / '.nojekyll').write_text('')
    archive = ROOT / 'quibly-free-site.zip'
    with zipfile.ZipFile(archive, 'w', zipfile.ZIP_DEFLATED) as bundle:
        for name in (*files, '.nojekyll'):
            bundle.write(output / name, name)
    print(f'Website folder: {output}')
    print(f'Website archive: {archive}')
    print('Before publishing, configure supabase-config.js and run supabase/workspaces.sql.')
    return archive


if __name__ == '__main__':
    build()
