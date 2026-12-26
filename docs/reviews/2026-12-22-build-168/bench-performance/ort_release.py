"""Compare: sessions kept after OCR (HEAD) / closed after OCR / arena disabled. One subprocess per variant."""
import subprocess, sys
CODE='''
import onnxruntime as ort,numpy as np,time,sys,gc,ctypes
A="assets/paddle_ocr/"  # run from the repo root
def rss(): return next(int(l.split()[1])//1024 for l in open("/proc/self/status") if l.startswith("VmRSS"))
mode=sys.argv[1]; b=rss()
o=ort.SessionOptions(); o.intra_op_num_threads=4; o.add_session_config_entry("session.intra_op.allow_spinning","0")
if mode=="noarena": o.enable_cpu_mem_arena=False
S=[ort.InferenceSession(A+f,o) for f in("det.onnx","rec.onnx")]; opened=rss()-b
n=[s.get_inputs()[0].name for s in S]; R=np.random.RandomState(1); t=time.time()
for _ in range(2):
    S[0].run(None,{n[0]:R.rand(1,3,960,736).astype("f")})
    for w in R.randint(2,33,30)*32: S[1].run(None,{n[1]:R.rand(1,3,48,int(w)).astype("f")})
el=time.time()-t; used=rss()-b
if mode=="closed": del S; gc.collect()
gc.collect(); ctypes.CDLL("libc.so.6").malloc_trim(0)
print(f"{mode:8s} opened +{opened} MB, after 2 pages +{used} MB, idle +{rss()-b} MB, ocr {el:.2f} s")
'''
for rep in range(3):
    for m in ("kept","closed","noarena"): subprocess.run([sys.executable,"-I","-c",CODE,m])
