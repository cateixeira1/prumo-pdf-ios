"""
Confere, fora do simulador, a biblioteca que PrumoPDFTests/VaultTests cifrou no iPhone, com o código do
Prumo para Windows (scripts/cofre_windows.py = app/vault.py do Windows):

- o arquivo de chaves (.prumo/cofre.prumo) abre com a senha e com a chave de recuperação;
- cada .prumo abre e tem o conteúdo esperado (SHA-256 em esperado.json), com o nome original nos metadados;
- .prumo/biblioteca.prumo é o library.json cifrado (kind "biblioteca"), com os caminhos .prumo e o favorito;
- uma alteração de um byte é recusada.

    python scripts/verify_vault.py <pasta>
"""
import hashlib
import json
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import cofre_windows as vault  # noqa: E402


def main(out: Path) -> int:
    lib = out / "biblioteca"
    if not (lib / ".prumo" / "cofre.prumo").exists():
        print(f"ERRO: {lib} não tem cofre (os testes do cofre rodaram?)")
        return 1
    expected = json.loads((out / "esperado.json").read_text(encoding="utf-8"))
    problems = []
    v = vault.Vault.load(lib / ".prumo" / "cofre.prumo")
    if v.unlock_password("senha errada do cofre"):
        problems.append("a senha errada abriu o cofre")
    if not v.unlock_password(expected["password"]):
        problems.append("a senha não abriu o cofre")
        print("\n".join("ERRO: " + p for p in problems))
        return 1
    r = vault.Vault.load(lib / ".prumo" / "cofre.prumo")
    if not r.unlock_recovery(expected["recovery"]):
        problems.append("a chave de recuperação não abriu o cofre")

    for name, digest in expected["files"].items():
        data, meta = v.open((lib / name).read_bytes(), want_meta=True)
        if hashlib.sha256(data).hexdigest() != digest:
            problems.append(f"{name}: conteúdo diferente")
        if not data.startswith(b"%PDF"):
            problems.append(f"{name}: não é PDF")
        if meta.get("sha256") != digest:
            problems.append(f"{name}: sha256 dos metadados diferente")
        if not str(meta.get("name", "")).lower().endswith(".pdf"):
            problems.append(f"{name}: metadados sem o nome original ({meta})")
        print(f"ok {name}: {len(data)} bytes, nome original {meta.get('name')!r}")

    raw, meta = v.open((lib / ".prumo" / "biblioteca.prumo").read_bytes(), want_meta=True)
    if meta.get("kind") != "biblioteca":
        problems.append(f"biblioteca.prumo: kind {meta.get('kind')!r}")
    rows = json.loads(raw.decode("utf-8"))
    paths = {row["path"]: row for row in rows}
    for name in expected["files"]:
        if name not in paths:
            problems.append(f"biblioteca.prumo não tem {name} ({sorted(paths)})")
    if not paths.get(expected["favorite"], {}).get("favorite"):
        problems.append(f"biblioteca.prumo: {expected['favorite']} deveria ser favorito")
    print(f"ok biblioteca.prumo: {len(rows)} entradas")

    blob = bytearray((lib / next(iter(expected["files"]))).read_bytes())
    blob[-40] ^= 1
    try:
        v.open(bytes(blob))
        problems.append("um arquivo alterado foi aceito")
    except vault.VaultError:
        print("ok arquivo alterado recusado")

    for p in problems:
        print("ERRO:", p)
    print("OK" if not problems else f"{len(problems)} problema(s)")
    return 1 if problems else 0


if __name__ == "__main__":
    sys.exit(main(Path(sys.argv[1])))
