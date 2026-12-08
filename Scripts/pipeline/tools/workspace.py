"""Paths and GT helpers shared by the pipeline eval and training tools; data, runs and venvs live outside the repository.

  AIDOKU_WORKSPACE  GT JSON, fold manifest and saved translations (default: the checkout's parent directory)
  AIDOKU_EVAL_DIR   runs/, caches, dumps, training scratch and venvs (default: WORKSPACE/port-eval)
"""
import collections, functools, json, os, pickle
from pathlib import Path

TOOLS = Path(__file__).resolve().parent
REPO = TOOLS.parents[2]
WORKSPACE = Path(os.environ.get('AIDOKU_WORKSPACE', REPO.parent))
EVAL = Path(os.environ.get('AIDOKU_EVAL_DIR', WORKSPACE / 'port-eval'))
RUNS = EVAL / 'runs'
GT = WORKSPACE / 'aidoku-unified-gt-20261116.json'
SIZE_CLUSTERS = WORKSPACE / 'review-source-size-clusters830-20261112/algorithm-cv/predicted-clusters830.json'
MANIFEST = WORKSPACE / 'pipeline-generalization-20261117/evaluation-audit/CANONICAL-GROUPED-SOURCE-MANIFEST.json'
REPLAY = WORKSPACE / 'release-830-live-20261119/full-d'
WEIGHTS = REPO / 'Aidoku/Resources/Translation/PipelineWeights.bin'
PYTHON = EVAL / 'langprobe/.venv/bin/python'        # numpy, PIL, scipy, shapely, lightgbm
MASK_PYTHON = EVAL / 'convmask/.venv/bin/python'    # + torch, cv2


def data(*parts):
    """A path under EVAL (data a tool keeps between runs), parent directories created."""
    p = EVAL.joinpath(*parts)
    p.parent.mkdir(parents=True, exist_ok=True)
    return p


def gt_cache(name):
    """Decorator: the function's value over the GT file, pickled at data('gt', name) and rebuilt when the GT changes."""
    def wrap(build):
        @functools.wraps(build)
        def cached():
            st = os.stat(GT); key = (str(GT), st.st_size, st.st_mtime_ns)
            path = data('gt', name)
            if path.exists():
                c = pickle.load(open(path, 'rb'))
                if c['key'] == key: return c['value']
            value = build()
            pickle.dump(dict(key=key, value=value), open(path, 'wb'))
            return value
        return cached
    return wrap


@gt_cache('lines.pkl')
def gt_lines():
    """{page: [GT line box (x0, y0, x1, y1)]}: canonical individual_premerge_bbox records, in file order."""
    out = collections.defaultdict(list)
    for r in json.load(open(GT))['records']:
        if r['scope'] == 'individual_premerge_bbox' and r.get('status') == 'canonical':
            xs = [p['x'] for p in r['label']['polygon']]; ys = [p['y'] for p in r['label']['polygon']]
            out[r['page_id']].append((min(xs), min(ys), max(xs), max(ys)))
    return dict(out)


def iou(a, b):
    """IoU of two (x0, y0, x1, y1) boxes, 0 when the union is empty."""
    ix = max(0, min(a[2], b[2]) - max(a[0], b[0])) * max(0, min(a[3], b[3]) - max(a[1], b[1]))
    u = (a[2] - a[0]) * (a[3] - a[1]) + (b[2] - b[0]) * (b[3] - b[1]) - ix
    return ix / u if u > 0 else 0


def folds():
    """{page: 'dev' | 'test' | 'f<fold>'} from the fold manifest."""
    return {p['page_id']: p['split'] if p['split'] in ('dev', 'test') else f"f{p['fold']}"
            for p in json.load(open(MANIFEST))['pages']}
