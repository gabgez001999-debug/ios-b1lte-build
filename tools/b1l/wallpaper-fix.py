#!/usr/bin/env python3
import argparse
import os
import plistlib
import re
import shutil
import sys

STRIPE_COLLECTION = '2939274C-F444-4AA8-806E-6E3FAFBA79B1'
STRIPE_IDENTIFIER = 7370
CLASS_RE = re.compile(r'(\d+)w-(\d+)h@(\d)x~iphone')


def twin_name(name, source, target):
    return name.replace(source, target)


def rewrite(value, source, target):
    if isinstance(value, dict):
        return {key: rewrite(item, source, target) for key, item in value.items()}
    if isinstance(value, list):
        return [rewrite(item, source, target) for item in value]
    if isinstance(value, str):
        return value.replace(source, target)
    return value


def make_twin(src, dst, source, target):
    for top, _, files in os.walk(src):
        here = os.path.join(dst, os.path.relpath(top, src).replace(source, target))
        os.makedirs(here, exist_ok=True)
        for name in files:
            path = os.path.join(top, name)
            out = os.path.join(here, name.replace(source, target))
            if name == 'Wallpaper.plist' and top == src:
                with open(path, 'rb') as handle:
                    meta = plistlib.load(handle)
                meta['logicalScreenClass'] = target
                if 'assets' in meta:
                    meta['assets'] = rewrite(meta['assets'], source, target)
                with open(out, 'wb') as handle:
                    plistlib.dump(meta, handle)
            else:
                try:
                    os.link(path, out)
                except OSError:
                    shutil.copy2(path, out)


def twins(root, targets):
    made = 0
    seen = {}
    for collection in sorted(os.listdir(root)):
        walls = os.path.join(root, collection, 'Wallpapers')
        if not os.path.isdir(walls):
            continue
        entries = sorted(os.listdir(walls))
        print('collection', collection, len(entries), 'entries')
        for name in entries:
            match = CLASS_RE.search(name)
            if match:
                seen[match.group(0)] = seen.get(match.group(0), 0) + 1
        for name in entries:
            if not name.endswith('.wallpaper'):
                continue
            match = CLASS_RE.search(name)
            if not match or match.group(3) != '3':
                continue
            group = [n for n in entries if n.endswith('.wallpaper') and
                     CLASS_RE.sub('', n) == CLASS_RE.sub('', name) and CLASS_RE.search(n) and CLASS_RE.search(n).group(3) == '3']
            best = max(group, key=lambda n: int(CLASS_RE.search(n).group(1)))
            if best != name:
                continue
            source = CLASS_RE.search(best).group(0)
            for target in targets:
                dst = os.path.join(walls, twin_name(best, source, target))
                if os.path.exists(dst):
                    continue
                make_twin(os.path.join(walls, best), dst, source, target)
                made += 1
    print('screen classes found:', seen)
    print('twins made:', made)
    return made


def stripe_present(root):
    for collection in os.listdir(root):
        if collection.upper().startswith(STRIPE_COLLECTION[:8]) or 'stripe' in collection.lower():
            print('stripe collection directory:', collection)
            return True
    return False


def default_stripe(library):
    path = os.path.join(library, 'Wallpaper', 'DefaultWallpapers~iphone.plist')
    if not os.path.exists(path):
        print('no', path)
        return False
    with open(path, 'rb') as handle:
        defaults = plistlib.load(handle)
    print('default wallpaper was:', defaults.get('default'))
    defaults['default'] = {'wallpaperIdentifier': STRIPE_IDENTIFIER, 'collectionIdentifier': STRIPE_COLLECTION}
    os.remove(path)
    with open(path, 'wb') as handle:
        plistlib.dump(defaults, handle)
    print('default wallpaper is now Stripe', STRIPE_IDENTIFIER)
    return True


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument('mounted_root')
    parser.add_argument('--keep-default', action='store_true')
    parser.add_argument('--classes', default='480w-1013h@3x~iphone,480w-1014h@3x~iphone')
    args = parser.parse_args()
    library = os.path.join(args.mounted_root, 'Library')
    collections = os.path.join(library, 'Wallpaper', 'Collections')
    if not os.path.isdir(collections):
        print('no', collections)
        for sub in ('', 'Library', 'Library/Wallpaper'):
            here = os.path.join(args.mounted_root, sub)
            print(here, sorted(os.listdir(here))[:60] if os.path.isdir(here) else 'missing')
        sys.exit(1)
    twins(collections, [c for c in args.classes.split(',') if c])
    if args.keep_default:
        print('default wallpaper left alone')
    elif stripe_present(collections):
        default_stripe(library)
    else:
        print('stripe collection not found; default left alone')


if __name__ == '__main__':
    main()
