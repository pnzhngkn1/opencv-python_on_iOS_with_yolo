import json
import os
import time
import traceback

import numpy as np
import cv2

_APP_DIR = os.path.dirname(os.path.abspath(__file__))


def _read_names_file(path):
    try:
        with open(path, "r", encoding="utf-8", errors="replace") as f:
            return [line.strip() for line in f if line.strip()]
    except Exception:
        return []


_COCO = _read_names_file(os.path.join(_APP_DIR, "coco.names"))

_state = {
    "net": None,
    "path": None,
    "name": None,
    "in_w": 640,
    "in_h": 640,
    "format": "standard",
    "classes": [],
    "class_source": "",
    "num_classes": 0,
}


def _read_varint(buf, pos):
    result = 0
    shift = 0
    n = len(buf)
    while True:
        if pos >= n:
            raise ValueError("truncated varint")
        b = buf[pos]
        pos += 1
        result |= (b & 0x7F) << shift
        if not (b & 0x80):
            return result, pos
        shift += 7
        if shift > 70:
            raise ValueError("varint too long")


def _fields(buf):
    pos = 0
    n = len(buf)
    while pos < n:
        tag, pos = _read_varint(buf, pos)
        field = tag >> 3
        wire = tag & 7
        if wire == 0:
            value, pos = _read_varint(buf, pos)
        elif wire == 1:
            value = buf[pos:pos + 8]
            pos += 8
        elif wire == 2:
            length, pos = _read_varint(buf, pos)
            value = buf[pos:pos + length]
            pos += length
        elif wire == 5:
            value = buf[pos:pos + 4]
            pos += 4
        else:
            raise ValueError("unsupported wire type %d" % wire)
        yield field, wire, value


def _parse_dim(buf):
    for field, wire, value in _fields(buf):
        if field == 1 and wire == 0:
            return int(value)
        if field == 2 and wire == 2:
            return value.decode("utf-8", "replace")
    return None


def _parse_value_info(buf):
    info = {"name": None, "dims": []}
    for field, wire, value in _fields(buf):
        if field == 1 and wire == 2:
            info["name"] = value.decode("utf-8", "replace")
        elif field == 2 and wire == 2:
            for f2, w2, v2 in _fields(value):
                if f2 == 1 and w2 == 2:
                    for f3, w3, v3 in _fields(v2):
                        if f3 == 2 and w3 == 2:
                            for f4, w4, v4 in _fields(v3):
                                if f4 == 1 and w4 == 2:
                                    info["dims"].append(_parse_dim(v4))
    return info


def _parse_onnx_io(path):
    with open(path, "rb") as fh:
        data = fh.read()
    graph = None
    for field, wire, value in _fields(data):
        if field == 7 and wire == 2:
            graph = value
            break
    if graph is None:
        return [], []
    inputs = []
    outputs = []
    for field, wire, value in _fields(graph):
        if field == 11 and wire == 2:
            inputs.append(_parse_value_info(value))
        elif field == 12 and wire == 2:
            outputs.append(_parse_value_info(value))
    return inputs, outputs


def _pick_input_size(inputs):
    for info in inputs:
        dims = info.get("dims") or []
        if len(dims) == 4 and isinstance(dims[1], int) and isinstance(dims[2], int) and isinstance(dims[3], int):
            if dims[1] == 3 and dims[2] > 0 and dims[3] > 0:
                return int(dims[3]), int(dims[2])
        if len(dims) == 4 and dims[3] == 3 and isinstance(dims[1], int) and isinstance(dims[2], int) and dims[1] > 0 and dims[2] > 0:
            return int(dims[2]), int(dims[1])
        if len(dims) >= 2 and isinstance(dims[-2], int) and isinstance(dims[-1], int) and dims[-2] > 0 and dims[-1] > 0:
            return int(dims[-1]), int(dims[-2])
    return None, None


def _load_classes(model_path, num_classes):
    stem = os.path.splitext(model_path)[0]
    for suffix in (".names", ".txt", ".labels"):
        cand = stem + suffix
        if os.path.isfile(cand):
            names = _read_names_file(cand)
            if names:
                return names, "sidecar:" + os.path.basename(cand)
    if num_classes == 80 and _COCO:
        return list(_COCO), "coco.names"
    return ["class_%d" % i for i in range(num_classes)], "generated"


def load_model_json(path):
    t0 = time.perf_counter()
    try:
        if not os.path.isfile(path):
            raise FileNotFoundError(path)
        inputs, outputs = _parse_onnx_io(path)
        in_w, in_h = _pick_input_size(inputs)
        input_source = "onnx" if (in_w and in_h) else "fallback"
        if not in_w or not in_h:
            in_w, in_h = 640, 640

        _state["net"] = None
        net = cv2.dnn.readNetFromONNX(path)
        load_ms = (time.perf_counter() - t0) * 1000.0

        dummy = np.zeros((1, 3, in_h, in_w), dtype=np.float32)
        net.setInput(dummy)
        t1 = time.perf_counter()
        out = net.forward()
        warm_ms = (time.perf_counter() - t1) * 1000.0

        out_shape = [int(x) for x in out.shape]
        pred = np.squeeze(out, axis=0)
        while pred.ndim > 2:
            pred = np.squeeze(pred, axis=0)
        if pred.ndim != 2:
            raise ValueError("unsupported output shape %r" % (out_shape,))
        a, b = pred.shape
        if min(a, b) == 6 and max(a, b) <= 1000:
            fmt = "end2end"
            classes, cls_src = _load_classes(path, 0)
            if not classes:
                if _COCO:
                    classes, cls_src = list(_COCO), "coco.names"
                else:
                    classes, cls_src = ["class_%d" % i for i in range(1000)], "generated"
            num_classes = len(classes)
        else:
            fmt = "standard"
            cols = min(a, b)
            if cols <= 4:
                raise ValueError("bad output shape %r" % (out_shape,))
            num_classes = cols - 4
            classes, cls_src = _load_classes(path, num_classes)

        _state.update({
            "net": net,
            "path": path,
            "name": os.path.basename(path),
            "in_w": in_w,
            "in_h": in_h,
            "format": fmt,
            "classes": classes,
            "class_source": cls_src,
            "num_classes": num_classes,
        })
        return json.dumps({
            "ok": True,
            "path": path,
            "name": os.path.basename(path),
            "in_w": in_w,
            "in_h": in_h,
            "input_source": input_source,
            "onnx_inputs": [[(d if isinstance(d, int) else str(d)) for d in (info.get("dims") or [])] for info in inputs],
            "onnx_outputs": [[(d if isinstance(d, int) else str(d)) for d in (info.get("dims") or [])] for info in outputs],
            "output_shape": out_shape,
            "format": fmt,
            "num_classes": num_classes,
            "class_source": cls_src,
            "load_ms": round(load_ms, 2),
            "warmup_ms": round(warm_ms, 2),
        })
    except Exception as exc:
        _state["net"] = None
        return json.dumps({"ok": False, "error": "%s: %s" % (type(exc).__name__, exc), "trace": traceback.format_exc()})


def _clamp_box(x1, y1, x2, y2, fw, fh):
    x1 = max(0.0, min(float(x1), float(fw)))
    y1 = max(0.0, min(float(y1), float(fh)))
    x2 = max(0.0, min(float(x2), float(fw)))
    y2 = max(0.0, min(float(y2), float(fh)))
    return x1, y1, x2, y2


def _postprocess(output, fw, fh, scale, pad_left, pad_top, conf, nms):
    classes = _state["classes"]
    fmt = _state["format"]
    pred = np.squeeze(output, axis=0)
    while pred.ndim > 2:
        pred = np.squeeze(pred, axis=0)
    if pred.ndim != 2:
        return []
    a, b = pred.shape
    results = []
    if fmt == "end2end":
        rows = pred if b == 6 else (pred.T if a == 6 else None)
        if rows is None:
            return []
        keep = rows[:, 4] >= conf
        rows = rows[keep]
        for row in rows:
            x1 = (float(row[0]) - pad_left) / scale
            y1 = (float(row[1]) - pad_top) / scale
            x2 = (float(row[2]) - pad_left) / scale
            y2 = (float(row[3]) - pad_top) / scale
            x1, y1, x2, y2 = _clamp_box(x1, y1, x2, y2, fw, fh)
            bw = x2 - x1
            bh = y2 - y1
            if bw < 1.0 or bh < 1.0:
                continue
            cid = int(round(float(row[5])))
            label = classes[cid] if 0 <= cid < len(classes) else "class_%d" % cid
            results.append({
                "label": label,
                "score": round(float(row[4]), 4),
                "class_id": cid,
                "x": int(round(x1)),
                "y": int(round(y1)),
                "w": int(round(bw)),
                "h": int(round(bh)),
            })
        results.sort(key=lambda r: r["score"], reverse=True)
        return results

    if a < b:
        pred = pred.T
    cols = pred.shape[1]
    if cols <= 4:
        return []
    class_scores = pred[:, 4:]
    cids = np.argmax(class_scores, axis=1)
    scores = class_scores[np.arange(class_scores.shape[0]), cids]
    mask = scores >= conf
    if not np.any(mask):
        return []
    pred = pred[mask]
    scores = scores[mask]
    cids = cids[mask]
    boxes_raw = pred[:, :4].astype(np.float32)
    cx = boxes_raw[:, 0]
    cy = boxes_raw[:, 1]
    bw = boxes_raw[:, 2]
    bh = boxes_raw[:, 3]
    x = (cx - bw * 0.5 - pad_left) / scale
    y = (cy - bh * 0.5 - pad_top) / scale
    w = bw / scale
    h = bh / scale
    x1 = np.clip(x, 0.0, max(fw - 1.0, 0.0))
    y1 = np.clip(y, 0.0, max(fh - 1.0, 0.0))
    x2 = np.clip(x + w, 0.0, float(fw))
    y2 = np.clip(y + h, 0.0, float(fh))
    bw2 = x2 - x1
    bh2 = y2 - y1
    valid = (bw2 >= 1.0) & (bh2 >= 1.0)
    if not np.any(valid):
        return []
    x1 = x1[valid]
    y1 = y1[valid]
    bw2 = bw2[valid]
    bh2 = bh2[valid]
    scores = scores[valid]
    cids = cids[valid]
    boxes = []
    score_list = []
    for i in range(len(x1)):
        boxes.append([
            int(round(float(x1[i]))),
            int(round(float(y1[i]))),
            int(round(float(bw2[i]))),
            int(round(float(bh2[i]))),
        ])
        score_list.append(float(scores[i]))
    indices = cv2.dnn.NMSBoxes(boxes, score_list, conf, nms)
    if indices is None:
        return []
    idx_arr = np.asarray(indices).reshape(-1)
    order = sorted([int(i) for i in idx_arr], key=lambda i: score_list[i], reverse=True)
    for i in order:
        cid = int(cids[i])
        label = classes[cid] if 0 <= cid < len(classes) else "class_%d" % cid
        bx, by, bw_i, bh_i = boxes[i]
        results.append({
            "label": label,
            "score": round(score_list[i], 4),
            "class_id": cid,
            "x": bx,
            "y": by,
            "w": bw_i,
            "h": bh_i,
        })
    return results


def _draw_debug_snapshot(bgr, detections, path):
    try:
        canvas = bgr.copy()
        for det in detections:
            x = int(det["x"])
            y = int(det["y"])
            w = int(det["w"])
            h = int(det["h"])
            cv2.rectangle(canvas, (x, y), (x + w, y + h), (0, 255, 0), 3)
            label = "%s %.2f" % (det["label"], float(det["score"]))
            ty = y - 8
            if ty < 18:
                ty = y + 22
            cv2.putText(canvas, label, (x + 2, ty), cv2.FONT_HERSHEY_SIMPLEX, 0.7, (0, 255, 0), 2)
        ok = cv2.imwrite(path, canvas, [int(cv2.IMWRITE_JPEG_QUALITY), 85])
        return bool(ok)
    except Exception:
        return False


def detect_json(nv12_bytes, width, height, rotate_cw, conf, nms, snapshot_path=""):
    t0 = time.perf_counter()
    try:
        net = _state["net"]
        if net is None:
            raise RuntimeError("no model loaded")
        w = int(width)
        h = int(height)
        if w <= 0 or h <= 0 or (w % 2) or (h % 2):
            raise ValueError("invalid frame dims %dx%d" % (w, h))
        conf = float(conf)
        nms = float(nms)
        need = w * h * 3 // 2
        raw = np.frombuffer(nv12_bytes, dtype=np.uint8)
        if raw.size < need:
            raise ValueError("nv12 buffer too small %d < %d" % (raw.size, need))
        arr = raw[:need].reshape(h * 3 // 2, w)
        bgr = cv2.cvtColor(arr, cv2.COLOR_YUV2BGR_NV12)
        if rotate_cw:
            bgr = cv2.rotate(bgr, cv2.ROTATE_90_CLOCKWISE)
        fh, fw = bgr.shape[:2]
        in_w = int(_state["in_w"])
        in_h = int(_state["in_h"])
        scale = min(in_w / float(fw), in_h / float(fh))
        nw = max(1, int(round(fw * scale)))
        nh = max(1, int(round(fh * scale)))
        t1 = time.perf_counter()
        resized = cv2.resize(bgr, (nw, nh), interpolation=cv2.INTER_LINEAR)
        pad_w = in_w - nw
        pad_h = in_h - nh
        left = pad_w // 2
        top = pad_h // 2
        if pad_w > 0 or pad_h > 0:
            padded = cv2.copyMakeBorder(
                resized, top, pad_h - top, left, pad_w - left,
                cv2.BORDER_CONSTANT, value=(114, 114, 114),
            )
        else:
            padded = resized
        blob = cv2.dnn.blobFromImage(
            padded, scalefactor=1.0 / 255.0, size=(in_w, in_h), swapRB=True, crop=False
        )
        t2 = time.perf_counter()
        net.setInput(blob)
        output = net.forward()
        t3 = time.perf_counter()
        detections = _postprocess(output, fw, fh, scale, left, top, conf, nms)
        t4 = time.perf_counter()
        snapshot_ok = False
        if snapshot_path:
            snapshot_ok = _draw_debug_snapshot(bgr, detections, snapshot_path)
        return json.dumps({
            "ok": True,
            "total_ms": round((t4 - t0) * 1000.0, 2),
            "pre_ms": round((t2 - t1) * 1000.0, 2),
            "infer_ms": round((t3 - t2) * 1000.0, 2),
            "post_ms": round((t4 - t3) * 1000.0, 2),
            "fw": fw,
            "fh": fh,
            "in_w": in_w,
            "in_h": in_h,
            "count": len(detections),
            "detections": detections,
            "snapshot": bool(snapshot_ok),
        })
    except Exception as exc:
        return json.dumps({"ok": False, "error": "%s: %s" % (type(exc).__name__, exc), "trace": traceback.format_exc()})
