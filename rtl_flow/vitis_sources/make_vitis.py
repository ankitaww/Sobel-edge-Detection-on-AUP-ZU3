# make_vitis.py - builds the platform + bare-metal app in Vitis 2025.2 from the XSA exported by Vivado.
#
#   vitis -s make_vitis.py  [path/to/your.xsa]
#
# The XSA path is argv[1], or the XSA_PATH environment variable, or the first *.xsa found in this
# folder, in ../vivado/out or in ../vivado. If anything here fails, do the same steps in the Vitis
# GUI (see the guide): the app only needs the 4 source files sobel_app.c, sobel_ref.h, sobel_addr.h.
import glob, os, sys
import vitis

here = os.path.dirname(os.path.abspath(__file__))
ws   = os.path.join(here, "ws")

cands = []
if len(sys.argv) > 1: cands.append(sys.argv[1])
if os.environ.get("XSA_PATH"): cands.append(os.environ["XSA_PATH"])
for d in (here, os.path.join(here, "..", "vivado", "out"), os.path.join(here, "..", "vivado")):
    cands += sorted(glob.glob(os.path.join(d, "*.xsa")))
xsa = next((os.path.abspath(c) for c in cands if os.path.isfile(c)), None)
if xsa is None:
    raise SystemExit("No .xsa found. Export it from Vivado (File > Export > Export Hardware, include bitstream) "
                     "and pass its path:  vitis -s make_vitis.py C:/path/to/design.xsa")
print("Using XSA:", xsa)

client = vitis.create_client()
client.set_workspace(ws)

plat = client.create_platform_component(name="sobel_plat", hw_design=xsa,
                                        os="standalone", cpu="psu_cortexa53_0")
plat.build()

xpfm = next(iter(glob.glob(os.path.join(ws, "sobel_plat", "export", "sobel_plat", "*.xpfm"))), None)
if xpfm is None:
    raise SystemExit("Platform build finished but no .xpfm was found under " + ws)

app = client.create_app_component(name="sobel_app", platform=xpfm, domain="standalone_psu_cortexa53_0")
app.import_files(from_loc=here, files=["sobel_app.c", "sobel_ref.h", "sobel_addr.h"], dest_dir_in_cmp="src")
app.build()
print("DONE. The ELF is under", os.path.join(ws, "sobel_app", "build"))
vitis.dispose()
