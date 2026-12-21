"""Find a plugin GUI screenshot online and save it as a thumbnail.

Output is a JSON object on stdout:
  {"results": [{"id": 1, "path": "...", "url": "..."}], "error": "...", "query": "..."}

Paths use forward slashes so the Lua side can read them without JSON unescaping.
"""

import html
import json
import os
import platform
import re
import subprocess
import sys
import time
import urllib.parse
import urllib.request

try:
    sys.stdout.reconfigure(encoding="utf-8", errors="replace")
except Exception:
    pass

USER_AGENT = (
    "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 "
    "(KHTML, like Gecko) Chrome/124.0.0.0 Safari/537.36"
)


def clean_plugin_title(raw_name):
    if not raw_name:
        return ""
    name = re.sub(r"^(?:VST3|VST|AU|CLAP):\s*", "", raw_name, flags=re.IGNORECASE)
    name = re.sub(r"\([^)]*\)", "", name)
    name = re.sub(
        r"\b(?:5\.1|5\.0|7\.1|m/s|m->s|s->s|mono|stereo|x64|x86)\b",
        "",
        name,
        flags=re.IGNORECASE,
    )
    return re.sub(r"\s+", " ", name).strip()


def trim_solid_borders(dest_path):
    if not os.path.exists(dest_path):
        return

    try:
        from PIL import Image

        img = Image.open(dest_path).convert("RGBA")
        width, height = img.size
        if width < 100 or height < 100:
            return

        corner = img.getpixel((0, 0))
        cr, cg, cb, ca = corner

        def is_bg(pixel):
            r, g, b, a = pixel
            if ca < 25:
                return a < 25
            return (
                abs(r - cr) < 12
                and abs(g - cg) < 12
                and abs(b - cb) < 12
                and abs(a - ca) < 12
            )

        step_x = max(1, width // 90)
        step_y = max(1, height // 90)
        top, bottom, left, right = 0, height - 1, 0, width - 1

        while top < height - 1 and all(is_bg(img.getpixel((x, top))) for x in range(0, width, step_x)):
            top += 1
        while bottom > top and all(is_bg(img.getpixel((x, bottom))) for x in range(0, width, step_x)):
            bottom -= 1
        while left < width - 1 and all(is_bg(img.getpixel((left, y))) for y in range(top, bottom, step_y)):
            left += 1
        while right > left and all(is_bg(img.getpixel((right, y))) for y in range(top, bottom, step_y)):
            right -= 1

        crop_w = right - left + 1
        crop_h = bottom - top + 1
        if (
            crop_w > width * 0.5
            and crop_h > height * 0.5
            and (left > 4 or top > 4 or right < width - 5 or bottom < height - 5)
        ):
            img.crop((left, top, right + 1, bottom + 1)).save(dest_path, "PNG")
            return
    except Exception:
        pass

    # macOS fallback without Pillow
    if platform.system() != "Darwin":
        return
    try:
        from AppKit import (  # type: ignore
            NSBitmapImageRep,
            NSGraphicsContext,
            NSImage,
            NSMakeRect,
            NSPNGFileType,
        )

        image = NSImage.alloc().initWithContentsOfFile_(dest_path)
        if not image:
            return
        rep = NSBitmapImageRep.imageRepWithData_(image.TIFFRepresentation())
        if not rep:
            return
        width = rep.pixelsWide()
        height = rep.pixelsHigh()
        if width < 100 or height < 100:
            return
        corner = rep.colorAtX_y_(0, 0)
        if not corner:
            return
        cr, cg, cb, ca = (
            corner.redComponent(),
            corner.greenComponent(),
            corner.blueComponent(),
            corner.alphaComponent(),
        )
        is_bg = (ca < 0.1) or (cr > 0.95 and cg > 0.95 and cb > 0.95) or (cr < 0.05 and cg < 0.05 and cb < 0.05)
        if not is_bg:
            return

        def is_same_bg(x, y):
            c = rep.colorAtX_y_(x, y)
            if not c:
                return True
            if ca < 0.1:
                return c.alphaComponent() < 0.1
            return (
                abs(c.redComponent() - cr) < 0.04
                and abs(c.greenComponent() - cg) < 0.04
                and abs(c.blueComponent() - cb) < 0.04
            )

        top, bottom, left, right = 0, height - 1, 0, width - 1
        step_x = max(1, width // 80)
        step_y = max(1, height // 80)
        while top < height - 1 and all(is_same_bg(x, top) for x in range(0, width, step_x)):
            top += 1
        while bottom > top and all(is_same_bg(x, bottom) for x in range(0, width, step_x)):
            bottom -= 1
        while left < width - 1 and all(is_same_bg(left, y) for y in range(top, bottom, step_y)):
            left += 1
        while right > left and all(is_same_bg(right, y) for y in range(top, bottom, step_y)):
            right -= 1
        crop_w = right - left + 1
        crop_h = bottom - top + 1
        if crop_w > width * 0.5 and crop_h > height * 0.5 and (left > 4 or top > 4 or right < width - 5 or bottom < height - 5):
            cropped_rep = NSBitmapImageRep.alloc().initWithBitmapDataPlanes_pixelsWide_pixelsHigh_bitsPerSample_samplesPerPixel_hasAlpha_isPlanar_colorSpaceName_bytesPerRow_bitsPerPixel_(
                None, crop_w, crop_h, 8, 4, True, False, "NSCalibratedRGBColorSpace", 0, 0
            )
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.setCurrentContext_(NSGraphicsContext.graphicsContextWithBitmapImageRep_(cropped_rep))
            rep.drawInRect_fromRect_operation_fraction_respectFlipped_hints_(
                NSMakeRect(0, 0, crop_w, crop_h),
                NSMakeRect(left, height - bottom - 1, crop_w, crop_h),
                1,
                1.0,
                True,
                None,
            )
            NSGraphicsContext.restoreGraphicsState()
            png_data = cropped_rep.representationUsingType_properties_(NSPNGFileType, None)
            if png_data:
                png_data.writeToFile_atomically_(dest_path, True)
    except Exception:
        pass


def build_query(plugin_name, vendor):
    clean_vendor = vendor if (vendor and vendor != "Unknown") else ""
    clean_name = clean_plugin_title(plugin_name)

    if clean_vendor:
        if clean_vendor.lower() in clean_name.lower():
            terms = [clean_name]
        else:
            terms = [clean_vendor, clean_name]
    else:
        terms = [clean_name]

    terms.append("VST plugin GUI screenshot interface -youtube -banner -promo")
    return " ".join(t for t in terms if t)


def fetch(url, timeout=6, referer=None):
    headers = {
        "User-Agent": USER_AGENT,
        "Accept-Language": "en-US,en;q=0.9",
    }
    if referer:
        headers["Referer"] = referer
    req = urllib.request.Request(url, headers=headers)
    with urllib.request.urlopen(req, timeout=timeout) as resp:
        return resp.read().decode("utf-8", errors="ignore")


def search_duckduckgo(query):
    errors = []
    raw = []
    try:
        page = fetch("https://duckduckgo.com/?q=" + urllib.parse.quote(query) + "&iax=images&ia=images")
        match = re.search(r"vqd=([\d-]+)", page) or re.search(r'vqd="([^"]+)"', page)
        if not match:
            errors.append("DuckDuckGo did not return a search token")
            return raw, errors
        vqd = match.group(1)
        api = (
            "https://duckduckgo.com/i.js?l=us-en&o=json&q="
            + urllib.parse.quote(query)
            + "&vqd="
            + urllib.parse.quote(vqd)
            + "&f=,,,&p=1"
        )
        data = json.loads(fetch(api, referer="https://duckduckgo.com/"))
        for item in data.get("results", []):
            img_url = item.get("image")
            width = int(item.get("width") or 0)
            height = int(item.get("height") or 0)
            if not img_url or width <= 0 or height <= 0:
                continue
            aspect = width / height
            if 0.7 <= aspect <= 2.6 and width >= 280 and height >= 200:
                raw.append((img_url, item.get("title", "")))
    except Exception as exc:
        errors.append("DuckDuckGo: " + str(exc)[:140])
    return raw, errors


def search_bing(query):
    errors = []
    raw = []
    try:
        page = fetch(
            "https://www.bing.com/images/search?q="
            + urllib.parse.quote(query)
            + "&form=HDRSC2&first=1&count=40&mkt=en-US&setlang=en-US&cc=US",
            referer="https://www.bing.com/",
        )
        # Each result carries an encoded JSON metadata block with title and page URL
        for block in re.findall(r'\bm="({&quot;.*?})"', page):
            try:
                data = json.loads(html.unescape(block))
            except Exception:
                continue
            img_url = data.get("murl")
            if img_url:
                text = " ".join(str(data.get(k) or "") for k in ("t", "purl", "desc"))
                raw.append((img_url, text))
            if len(raw) >= 40:
                break
        if not raw:
            for found in re.findall(r'murl&quot;:&quot;(.*?)&quot;', page):
                raw.append((html.unescape(found), ""))
    except Exception as exc:
        errors.append("Bing: " + str(exc)[:140])
    return raw, errors


def search_google(query):
    errors = []
    raw = []
    try:
        page = fetch(
            "https://www.google.com/search?q=" + urllib.parse.quote(query) + "&tbm=isch",
            referer="https://www.google.com/",
        )
        found = re.findall(r'["\'](https?://[^"\']+\.(?:png|jpg|jpeg|webp))["\']', page, re.IGNORECASE)
        for url in found:
            if "gstatic" not in url and "google" not in url:
                raw.append((url, ""))
    except Exception as exc:
        errors.append("Google: " + str(exc)[:140])
    return raw, errors


def normalize_token(text):
    return re.sub(r"[^a-z0-9]+", "", (text or "").lower())


def search_candidate_urls(plugin_name, vendor):
    query = build_query(plugin_name, vendor)
    raw = []
    notes = []

    for search in (search_bing, search_duckduckgo, search_google):
        found, errors = search(query)
        notes.extend(errors)
        for item in found:
            if item[0] not in [entry[0] for entry in raw]:
                raw.append(item)
        if len(raw) >= 20:
            break

    if not raw:
        return [], query, notes

    bad_keywords = [
        "youtube",
        "ytimg",
        "banner",
        "header",
        "boxshot",
        "bundle",
        "promo",
        "logo",
        "cover",
        "sale",
        "discount",
        "reverb.com",
        "ebay",
        "sweetwater.com/store",
        "thomann",
        "used-gear",
        "hardware-rack",
        "rackunit",
        "gear-photo",
        "maxresdefault",
        "hqdefault",
        "sddefault",
        "susercontent",
        "shopee",
        "aliexpress",
        "alibaba",
        "taobao",
        "wildberries",
        "ozon.ru",
        "market.yandex",
        "amazon.",
    ]
    good_keywords = ["plugin", "vst", "gui", "screenshot", "software", "interface", "uad", "audio"]

    norm_name = normalize_token(clean_plugin_title(plugin_name))
    norm_vendor = normalize_token("" if vendor in (None, "", "Unknown") else vendor)
    name_words = [
        word
        for word in re.split(r"[^a-z0-9]+", clean_plugin_title(plugin_name).lower())
        if len(word) >= 4
    ]

    scored = []
    rejected = 0
    for url, text in raw:
        combined_text = (url + " " + (text or "")).lower()
        if any(bad in combined_text for bad in bad_keywords):
            rejected += 1
            continue

        haystack = normalize_token(url + " " + (text or ""))
        relevant = False
        if norm_vendor and len(norm_vendor) >= 4 and norm_vendor in haystack:
            relevant = True
        elif norm_name and len(norm_name) >= 5 and norm_name in haystack:
            relevant = True
        elif any(word in haystack for word in name_words):
            relevant = True

        if not relevant:
            rejected += 1
            continue

        score = sum(2 for good in good_keywords if good in combined_text)
        if ".png" in url.lower():
            score += 3
        scored.append((score, url))

    if not scored:
        notes.append("Filtered out %d unrelated image(s)." % rejected)
        return [], query, notes

    scored.sort(key=lambda item: item[0], reverse=True)
    return [url for _, url in scored], query, notes


def convert_to_png(source_path, dest_path):
    try:
        from PIL import Image

        with Image.open(source_path) as img:
            img.save(dest_path, "PNG")
        return True
    except Exception:
        pass

    if platform.system() == "Darwin":
        subprocess.run(["sips", "-s", "format", "png", source_path, "--out", dest_path], capture_output=True)
        return os.path.exists(dest_path) and os.path.getsize(dest_path) > 1000

    source_win = source_path.replace("/", "\\").replace("'", "''")
    dest_win = dest_path.replace("/", "\\").replace("'", "''")
    ps_cmd = (
        "Add-Type -AssemblyName System.Drawing; "
        f"$img = [System.Drawing.Image]::FromFile('{source_win}'); "
        f"$img.Save('{dest_win}', [System.Drawing.Imaging.ImageFormat]::Png); "
        "$img.Dispose()"
    )
    subprocess.run(
        ["powershell", "-NoProfile", "-ExecutionPolicy", "Bypass", "-Command", ps_cmd],
        capture_output=True,
    )
    return os.path.exists(dest_path) and os.path.getsize(dest_path) > 1000


def image_is_usable(dest_path):
    try:
        from PIL import Image

        with Image.open(dest_path) as img:
            width, height = img.size
        if width < 240 or height < 140:
            return False
        aspect = width / float(height)
        return 0.35 <= aspect <= 3.4
    except Exception:
        return True


def download_and_convert(img_url, dest_path):
    try:
        os.makedirs(os.path.dirname(dest_path), exist_ok=True)
        tmp_file = dest_path + ".tmp"
        req = urllib.request.Request(img_url, headers={"User-Agent": USER_AGENT})
        with urllib.request.urlopen(req, timeout=6) as resp:
            raw = resp.read(8 * 1024 * 1024)
        if len(raw) < 3000:
            return False
        with open(tmp_file, "wb") as handle:
            handle.write(raw)

        converted = convert_to_png(tmp_file, dest_path)
        try:
            os.remove(tmp_file)
        except Exception:
            pass

        if converted and os.path.exists(dest_path) and os.path.getsize(dest_path) > 1000:
            if not image_is_usable(dest_path):
                try:
                    os.remove(dest_path)
                except Exception:
                    pass
                return False
            trim_solid_borders(dest_path)
            return True
    except Exception:
        pass
    return False


def search_all_candidates_json(plugin_name, vendor, out_dir, out_file=None):
    os.makedirs(out_dir, exist_ok=True)
    now = time.time()
    for old_name in os.listdir(out_dir):
        if old_name.startswith("cand_") and old_name.lower().endswith(".png"):
            old_path = os.path.join(out_dir, old_name)
            try:
                if now - os.path.getmtime(old_path) > 3600:
                    os.remove(old_path)
            except Exception:
                pass

    candidates, query, notes = search_candidate_urls(plugin_name, vendor)
    job_id = int(now * 1000)

    results = []
    if candidates:
        from concurrent.futures import ThreadPoolExecutor, as_completed

        tasks = {}
        with ThreadPoolExecutor(max_workers=4) as pool:
            for index, img_url in enumerate(candidates[:6], start=1):
                dest_path = os.path.join(out_dir, "cand_%d_%d.png" % (job_id, index))
                tasks[pool.submit(download_and_convert, img_url, dest_path)] = (index, img_url, dest_path)

            for future in as_completed(tasks):
                index, img_url, dest_path = tasks[future]
                try:
                    ok = future.result()
                except Exception:
                    ok = False
                if ok:
                    results.append(
                        {
                            "id": index,
                            "path": dest_path.replace("\\", "/"),
                            "url": img_url,
                        }
                    )

    results.sort(key=lambda item: item["id"])

    error = ""
    if not results:
        if candidates:
            error = "Found image links, but none could be downloaded."
        else:
            error = "The image search returned no usable results."
        if notes:
            error += " " + "; ".join(notes[:3])

    payload = {"results": results, "error": error, "query": query, "notes": notes[:5]}
    text = json.dumps(payload, ensure_ascii=False)

    if out_file:
        tmp_out = out_file + ".tmp"
        with open(tmp_out, "w", encoding="utf-8") as handle:
            handle.write(text)
        os.replace(tmp_out, out_file)
    else:
        print(text)


def search_and_download_image(plugin_name, vendor, dest_path):
    candidates, _, _ = search_candidate_urls(plugin_name, vendor)
    for img_url in candidates[:8]:
        if download_and_convert(img_url, dest_path):
            return "SUCCESS"
    return "NO_IMAGE"


if __name__ == "__main__":
    args = list(sys.argv[1:])
    out_file = None
    if "--out" in args:
        out_index = args.index("--out")
        if out_index + 1 < len(args):
            out_file = args[out_index + 1]
        del args[out_index:out_index + 2]

    if len(args) >= 3 and args[2] == "--search-all":
        # Backwards-compatible: name vendor --search-all out_dir
        p_name = args[0]
        p_vendor = args[1]
        out_dir = args[3] if len(args) > 3 else os.path.join(os.path.expanduser("~"), "reapretty_candidates")
        search_all_candidates_json(p_name, p_vendor, out_dir, out_file)
    elif len(args) >= 3:
        p_name = args[0]
        p_vendor = args[1]
        out_path = args[2]
        print(search_and_download_image(p_name, p_vendor, out_path))
    elif len(args) >= 1:
        p_name = args[0]
        out_path = args[1] if len(args) > 1 else os.path.join(os.path.expanduser("~"), "thumb.png")
        print(search_and_download_image(p_name, "Unknown", out_path))
    else:
        print("NO_PATH")
