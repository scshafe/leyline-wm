"""Developer ID, notarized disk images and authenticated Sparkle feeds."""
from __future__ import annotations

import hashlib
import json
import plistlib
import re
import shutil
import subprocess
import tempfile
import xml.etree.ElementTree as XML
from pathlib import Path

from privacy_audit import github_repository_parts

POLICY = json.loads((Path(__file__).resolve().parents[2]/'packaging/release-policy.json').read_text())
ACCOUNT = 'org.leyline.updates'
SPARKLE = '{http://www.andymatuschak.org/xml-namespaces/sparkle}'


def command(*args):
    result = subprocess.run([str(a) for a in args], text=True, capture_output=True)
    if result.returncode:
        raise RuntimeError(f'{args[0]} failed: {result.stderr[-1000:]}')
    return result.stdout.strip()


def resolve_identity(selector: str, identities: str) -> str:
    matches = [fingerprint for fingerprint, label in re.findall(
        r'([0-9A-F]{40}) "(Developer ID Application: [^"\n]+ \([A-Z0-9]{10}\))"', identities)
        if selector == label or selector.upper() == fingerprint]
    if len(matches) != 1:
        raise RuntimeError('Select one valid Developer ID Application identity by full label or SHA-1 fingerprint')
    return matches[0]


def preflight(selector, profile, sdk):
    identity = resolve_identity(selector, command('/usr/bin/security', 'find-identity', '-v', '-p', 'codesigning'))
    if command(sdk/'bin/generate_keys', '--account', ACCOUNT, '-p') != POLICY['update_public_key']:
        raise RuntimeError('The local Sparkle account does not match the pinned update key')
    command('/usr/bin/xcrun', 'notarytool', 'history', '--keychain-profile', profile, '--output-format', 'json')
    return identity


def unpack_sdk(archive, sdk):
    if hashlib.sha256(archive.read_bytes()).hexdigest() != POLICY['sparkle_sha256']:
        raise RuntimeError('Unexpected Sparkle SDK checksum')
    sdk.mkdir()
    command('/usr/bin/tar', '-xf', archive, '-C', sdk)


def configure(app, recovery, sdk, repository, preview):
    contents = app/'Contents'
    info = contents/'Info.plist'
    settings = plistlib.loads(info.read_bytes())
    if preview:
        settings['CFBundleIdentifier'] = 'org.leyline.preview'
    else:
        if repository != POLICY['public_repository']:
            raise RuntimeError('Update repository does not match release policy')
        github_repository_parts(repository)
        settings.update(SUFeedURL=repository+'/releases/latest/download/appcast.xml',
                        SUPublicEDKey=POLICY['update_public_key'], SURequireSignedFeed=True,
                        SUVerifyUpdateBeforeExtraction=True, SURequireFeedBundleIdentifier=True,
                        SUEnableAutomaticChecks=True, SUAutomaticallyUpdate=False)
    info.write_bytes(plistlib.dumps(settings))
    framework = contents/'Frameworks/Sparkle.framework'
    shutil.copytree(sdk/'Sparkle.framework', framework, symlinks=True)
    shutil.copy2(sdk/'LICENSE', contents/'Resources/Sparkle-LICENSE.txt')
    shutil.copytree(recovery, contents/'Helpers'/recovery.name, symlinks=True)
    return framework


def sign(path, identity):
    options = ['--options', 'runtime', '--timestamp'] if identity else ['--timestamp=none']
    command('/usr/bin/codesign', '--force', '--sign', identity or '-', *options, path)
    command('/usr/bin/codesign', '--verify', '--deep', '--strict', path)


def sign_bundles(app, recovery, framework, identity):
    version = framework/'Versions/B'
    for item in ['XPCServices/Downloader.xpc', 'XPCServices/Installer.xpc', 'Autoupdate', 'Updater.app']:
        sign(version/item, identity)
    sign(framework, identity)
    sign(recovery, identity)
    sign(app/'Contents/Helpers'/recovery.name, identity)
    sign(app, identity)


def notarize(target, profile):
    # The app's parent is archived wholesale for the downloadable ZIP.
    with tempfile.TemporaryDirectory(prefix='leyline-submission-') as scratch:
        upload = target
        if target.suffix == '.app':
            upload = Path(scratch)/(target.stem+'.submission.zip')
            command('/usr/bin/ditto', '-c', '-k', '--keepParent', target, upload)
        receipt = json.loads(command('/usr/bin/xcrun', 'notarytool', 'submit', upload,
                                     '--keychain-profile', profile, '--wait', '--output-format', 'json'))
    if receipt.get('status') != 'Accepted' or not receipt.get('id'):
        raise RuntimeError(f"Apple did not accept {target.name} (submission {receipt.get('id')})")
    for action in ['staple', 'validate']:
        command('/usr/bin/xcrun', 'stapler', action, target)
    command('/usr/bin/codesign', '--verify', '--deep', '--strict', target)
    mode = ['execute'] if target.suffix == '.app' else ['open', '--context', 'context:primary-signature']
    command('/usr/sbin/spctl', '--assess', '--type', *mode, target)
    return receipt['id']


def image(app, destination, identity):
    with tempfile.TemporaryDirectory(prefix='leyline-disk-') as scratch:
        stage = Path(scratch)
        command('/usr/bin/ditto', app, stage/app.name)
        (stage/'Applications').symlink_to('/Applications')
        command('/usr/bin/hdiutil', 'create', '-volname', 'Leyline', '-srcfolder', stage,
                '-fs', 'HFS+', '-format', 'UDZO', destination)
    if identity:
        sign(destination, identity)
    command('/usr/bin/hdiutil', 'verify', destination)


def appcast(sdk, dmg, version, repository):
    directory = sdk.parent/'feed'
    directory.mkdir()
    shutil.copy2(dmg, directory/dmg.name)
    prefix = f'{repository}/releases/download/v{version}/'
    command(sdk/'bin/generate_appcast', '--account', ACCOUNT, '--maximum-deltas', '0',
            '--download-url-prefix', prefix, directory)
    feed = directory/'appcast.xml'
    verify = [sdk/'bin/sign_update', '--account', ACCOUNT, '--verify']
    command(*verify, feed)
    root = XML.parse(feed)
    items = root.findall('channel/item')
    if (len(items) != 1 or items[0].findtext(SPARKLE+'version') != version
            or root.findtext('channel/'+SPARKLE+'bundleIdentifier') != 'org.leyline'):
        raise RuntimeError('Wrong appcast version, bundle or item count')
    enclosure = items[0].find('enclosure')
    if (enclosure is None or enclosure.get('url') != prefix+dmg.name
            or enclosure.get('length') != str(dmg.stat().st_size)
            or not enclosure.get(SPARKLE+'edSignature')):
        raise RuntimeError('Wrong appcast enclosure')
    command(*verify, dmg, enclosure.get(SPARKLE+'edSignature'))
    return Path(shutil.copy2(feed, dmg.parent/feed.name))


def cask(dmg, version, repository):
    github_repository_parts(repository)
    path = dmg.parent/'leyline-app.rb'
    path.write_text(f'''cask "leyline-app" do
  version "{version}"
  sha256 "{hashlib.sha256(dmg.read_bytes()).hexdigest()}"

  url "{repository}/releases/download/v#{'{version}'}/{dmg.name.replace(version, "#{version}")}"
  name "Leyline"
  desc "Native window manager with per-Space controls"
  homepage "{repository}"

  auto_updates true
  depends_on macos: :sonoma
  depends_on formula: "jq"

  app "Leyline.app"
  binary "#{'{appdir}'}/Leyline.app/Contents/Resources/leyline/bin/ley"

  uninstall launchctl: "org.leyline.leylined",
            delete:    "~/Library/LaunchAgents/org.leyline.leylined.plist"

  caveats <<~EOS
    Open Leyline from Applications to start the per-user service.
    Enable Accessibility and Input Monitoring when prompted.
  EOS
end
''')
    return path
