"""Resident memory of the PaddleOCR sessions the app opens at every launch, then after OCR-ing one page-sized input."""
import onnxruntime as ort, numpy as np, time, sys, gc
A='assets/paddle_ocr/'  # run from the repo root
def rss():
    for l in open('/proc/self/status'):
        if l.startswith(('VmRSS','VmHWM')): yield int(l.split()[1])//1024
def show(t): h,r=rss(); print(f'{t}: RSS {r} MB (peak {h} MB)')
show('baseline')
o=ort.SessionOptions(); o.intra_op_num_threads=4; o.add_session_config_entry('session.intra_op.allow_spinning','0')
o.graph_optimization_level=ort.GraphOptimizationLevel.ORT_ENABLE_ALL
t=time.time(); det=ort.InferenceSession(A+'det.onnx',o); rec=ort.InferenceSession(A+'rec.onnx',o)
print('load ms',round((time.time()-t)*1000)); show('both sessions open')
di=det.get_inputs()[0].name; ri=rec.get_inputs()[0].name
def page():
    t=time.time(); det.run(None,{di:np.random.rand(1,3,960,736).astype('f')}); d=time.time()-t
    t=time.time()
    for w in np.random.RandomState(1).randint(20,1024//32+1,50)*32: rec.run(None,{ri:np.random.rand(1,3,48,int(w)).astype('f')})
    return d,time.time()-t
for i in range(3):
    d,r=page(); gc.collect(); show(f'page {i+1} det {d*1000:.0f} ms rec(50 lines) {r*1000:.0f} ms')
time.sleep(1); show('idle after OCR')
