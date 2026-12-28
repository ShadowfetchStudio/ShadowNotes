"""Developer ID certification with the studio's Xcode export workflow. Never publishes."""
import argparse, hashlib, os, plistlib, re, subprocess, sys
from pathlib import Path
root = Path(__file__).resolve().parents[1]

def release_name(app):
    with (app / 'Contents/Info.plist').open('rb') as stream:
        version = plistlib.load(stream).get('CFBundleShortVersionString')
    if not isinstance(version, str) or not re.fullmatch(r'[0-9]+(?:\.[0-9]+){0,2}', version):
        raise ValueError('Missing or invalid release version in exported app')
    return f'ShadowNotes-{version}-macOS.zip'

def run(*args):
    subprocess.run(args, check=True)
def check(app):
    run('codesign','--verify','--deep','--strict','--verbose=2',app)
    for binary in [app/'Contents/MacOS/ShadowNotes',app/'Contents/Helpers/shadownotes-agent']:
        if set(subprocess.check_output(['lipo','-archs',binary],text=True).split()) != {'arm64','x86_64'}:
            raise RuntimeError('Unexpected architecture set')
        details = subprocess.check_output(['codesign','-dvv',binary],stderr=subprocess.STDOUT,text=True)
        if not all(word in details for word in ['runtime','Timestamp=',f'TeamIdentifier={team}','Authority=Developer ID Application:']):
            raise RuntimeError('Unexpected signing metadata')

if __name__ == '__main__':
    sys.path.insert(0, str(root.parent / 'shadowfetch-release'))
    import xcode_export
    parser=argparse.ArgumentParser()
    parser.add_argument('stage', choices=['sign','submit','finish'])
    parser.add_argument('directory',type=Path)
    opts=parser.parse_args()
    out=opts.directory.resolve()
    app=out/'ShadowNotes.app'
    team=os.environ.get('APPLE_TEAM_ID','MJ53Q33F9P')
    identity=os.environ.get('SIGNING_SHA1','Developer ID Application')
    receipt=out/'submission.txt'
    if opts.stage=='sign':
        out.mkdir(parents=True,exist_ok=False)
        run('ditto',root/'build/DD/Build/Products/Release/ShadowNotes.app',app)
        for target in [app/'Contents/Helpers/shadownotes-agent',app]:
            extra=['--entitlements',root/'App/ShadowNotes.entitlements'] if target==app else []
            run('codesign','--force','--timestamp','--options','runtime','--sign',identity,*extra,target)
        check(app)
    elif opts.stage=='submit':
        check(app)
        if receipt.exists() or app.with_suffix('.xcarchive').exists():
            raise RuntimeError('Review existing upload before retrying')
        receipt.write_text(xcode_export.upload(app,team,identity)+'\n')
    else:
        final=xcode_export.export(app,team,receipt.read_text().strip())
        check(final)
        run('xcrun','stapler','validate',final)
        run('spctl','--assess','--type','execute','-vv',final)
        package=out/release_name(final)
        if package.exists(): raise FileExistsError(package)
        run('ditto','-c','-k','--keepParent',final,package)
        extracted=out/'Verified/ShadowNotes.app'
        run('ditto','-x','-k',package,extracted.parent)
        check(extracted)
        if release_name(extracted) != package.name:
            raise RuntimeError('Extracted app version differs from release filename')
        run('xcrun','stapler','validate',extracted)
        run('spctl','--assess','--type','execute','-vv',extracted)
        digest=hashlib.sha256(package.read_bytes()).hexdigest()
        (out/'SHA256.txt').write_text(digest+'  '+package.name+'\n')
        print(digest)
