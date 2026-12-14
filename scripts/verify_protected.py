"""
Confere, fora do simulador, os PDFs com senha que os testes do iPhone gravaram (PrumoPDFTests/V1172Tests):
cifra AES-256 revisão 6 (/V 5, /R 6, /AESV3), não abre sem a senha nem com a senha errada, abre com a senha
e o texto das páginas volta. Usa o pypdf (com cryptography) e, se estiver instalado, o qpdf --check (o mesmo
motor do pikepdf, que o Prumo para Windows usa para gravar).

    python scripts/verify_protected.py <pasta>
"""
import shutil
import subprocess
import sys
from pathlib import Path

from pypdf import PdfReader

PASSWORD = "Sigilo-Ana-2026"           # a senha dos testes (V1172Tests.password)
MARKERS = {"protegido-pdfkit.pdf": "MARCADOR-A-1", "protegido-objstm.pdf": "MARCADOR-OBJSTM"}


def check(path: Path) -> list[str]:
    problems = []
    raw = path.read_bytes()
    if b"XYZZY" in raw:
        problems.append("texto às claras no arquivo")
    reader = PdfReader(path, strict=True)
    if not reader.is_encrypted:
        return ["sem criptografia"]
    enc = reader.trailer["/Encrypt"].get_object()
    cfm = enc["/CF"]["/StdCF"]["/CFM"]
    if (enc["/V"], enc["/R"], cfm, enc["/Length"]) != (5, 6, "/AESV3", 256):
        problems.append(f"cifra V={enc['/V']} R={enc['/R']} CFM={cfm} Length={enc.get('/Length')}")
    if reader.decrypt("errada-errada-1"):
        problems.append("abriu com a senha errada")
    if not reader.decrypt(PASSWORD):
        return problems + ["não abriu com a senha"]
    text = "".join(page.extract_text() or "" for page in reader.pages)
    marker = MARKERS.get(path.name)
    if marker and marker not in text:
        problems.append(f"texto da página não voltou ({text[:80]!r})")
    if shutil.which("qpdf"):
        out = subprocess.run(["qpdf", f"--password={PASSWORD}", "--check", str(path)], capture_output=True, text=True)
        if out.returncode != 0 or "No syntax or stream encoding errors" not in out.stdout:
            problems.append("qpdf --check: " + (out.stdout + out.stderr)[-300:])
        shown = subprocess.run(["qpdf", f"--password={PASSWORD}", "--show-encryption", str(path)],
                               capture_output=True, text=True).stdout
        if "R = 6" not in shown or "AESv3" not in shown:
            problems.append("qpdf --show-encryption: " + shown)
    return problems


def main(folder: str) -> int:
    files = sorted(Path(folder).glob("*.pdf"))
    if not files:
        print("ERRO: nenhum PDF com senha encontrado")
        return 1
    bad = 0
    for f in files:
        try:
            problems = check(f)
        except Exception as exc:  # noqa: BLE001
            problems = [f"ERRO {exc}"]
        print(f"{f.name}: {'OK' if not problems else 'FALHA ' + '; '.join(problems)} ({f.stat().st_size} bytes)")
        bad += bool(problems)
    print("qpdf:", "conferido" if shutil.which("qpdf") else "não instalado (só pypdf)")
    return 1 if bad else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1]))
