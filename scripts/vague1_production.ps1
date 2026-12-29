<#
  Vague 1 — mise en production (à lancer APRÈS le script SQL de la phase 2 sur la branche production de Neon).

  Usage (dossier FastAPIProject, Docker Desktop démarré) :
    powershell -ExecutionPolicy Bypass -File scripts\vague1_production.ps1
    powershell -ExecutionPolicy Bypass -File scripts\vague1_production.ps1 -SkipDocker   # données seulement

  Ce que fait le script :
    1. vérifie que .env pointe sur la PRODUCTION (pas sur la branche de test) ;
    2. vérifie que le SQL de la phase 2 est bien appliqué en production (disponible = false, est_principal) ;
    3. reconstruit le cache RAG de production (aperçu, --apply, --check) ;
    4. relance les contrôles déterministes (run_scenarios) ;
    5. construit et pousse l'image Docker de l'API (latest + tag daté) ;
    6. affiche les commandes à lancer sur l'instance EC2.
  Journaux dans .vague1_logs\production\ (aucun secret n'y est écrit).
#>
param([switch]$SkipDocker)

$ErrorActionPreference = "Stop"
$root = Split-Path -Parent $PSScriptRoot
Set-Location $root
$py = Join-Path $root ".venv\Scripts\python.exe"
$logs = Join-Path $root ".vague1_logs\production"
New-Item -ItemType Directory -Force -Path $logs | Out-Null
Get-ChildItem $logs -File -ErrorAction SilentlyContinue | Remove-Item -Force
$utf8 = New-Object System.Text.UTF8Encoding($false)
$env:PYTHONIOENCODING = "utf-8"
$env:PYTHONUTF8 = "1"
$branchEp = "ep-green-darkness-axzzcmty"     # branche de test maj-2026-12 : ne doit PAS apparaître
$tag = "2026-12-28-vague1"

function Log($msg) { $line = "[{0}] {1}" -f (Get-Date -Format "HH:mm:ss"), $msg; Write-Host $line; Add-Content -Path "$logs\resume.txt" -Value $line -Encoding UTF8 }
function Run($name, [string]$exe, [string[]]$exeArgs) {
  Log "→ $name"
  $out = Join-Path $logs "$name.txt"; $err = Join-Path $logs "$name.err.txt"
  $proc = Start-Process -FilePath $exe -ArgumentList $exeArgs -WorkingDirectory $root -NoNewWindow -PassThru -RedirectStandardOutput $out -RedirectStandardError $err
  $null = $proc.Handle; $proc.WaitForExit(); $code = $proc.ExitCode
  if ((Test-Path $err) -and (Get-Item $err).Length -gt 0) { Add-Content -Path $out -Value (Get-Content $err -Raw -Encoding UTF8) -Encoding UTF8 }
  Remove-Item $err -Force -ErrorAction SilentlyContinue
  Log ("  code de sortie : {0}" -f $code)
  if ($code -ne 0) {
    Get-Content $out -Tail 25 -Encoding UTF8 | ForEach-Object { Log "  | $_" }
    throw "$name a échoué (détail ci-dessus et dans $name.txt)"
  }
}

try {
  # 1. .env sur la production
  $envText = [IO.File]::ReadAllText((Join-Path $root ".env"), $utf8)
  if ($envText.Contains($branchEp)) { throw ".env pointe encore sur la branche de test : remets la production (copy .env.main .env) puis relance." }
  Log "OK : .env ne pointe pas sur la branche de test"

  # 2. SQL de la phase 2 appliqué en production ?
  $probe = Join-Path $logs "verif.py"
  [IO.File]::WriteAllText($probe, @'
import os, sys
sys.path.insert(0, os.getcwd())   # le script vit dans .vague1_logs : on importe depuis la racine
from app.Rag import canonical
p = canonical.fetch_sync("profile")[0]
e = canonical.fetch_sync("experiences")
print("disponible=", p.get("disponible"))
print("est_principal=", any("est_principal" in r for r in e))
print("titre=", p.get("titre_professionnel"))
'@, $utf8)
  Run "0_verif_sql" $py @($probe)
  $verif = Get-Content (Join-Path $logs "0_verif_sql.txt") -Raw -Encoding UTF8
  Remove-Item $probe -Force
  if ($verif -notmatch "disponible= False" -or $verif -notmatch "est_principal= True") {
    throw "Le SQL de la phase 2 n'est pas appliqué en production (voir 0_verif_sql.txt). Lance-le d'abord dans le SQL Editor, branche production."
  }
  Log "OK : SQL de la phase 2 bien appliqué en production"

  # 3-4. Cache RAG de production + contrôles
  Run "1_cache_apercu"  $py @("-m", "app.rebuild_knowledge_cache")
  Run "2_cache_apply"   $py @("-m", "app.rebuild_knowledge_cache", "--apply")
  Run "3_cache_check"   $py @("-m", "app.rebuild_knowledge_cache", "--check")
  Run "4_run_scenarios" $py @("-m", "app.evaluation.run_scenarios")

  # 5. Image Docker
  if ($SkipDocker) {
    Log "Docker sauté (-SkipDocker)"
  } else {
    Run "5_docker_build" "docker" @("build", "-t", "kpo237/cv-chatbot-api:latest", "-t", "kpo237/cv-chatbot-api:$tag", ".")
    Run "6_docker_push_tag" "docker" @("push", "kpo237/cv-chatbot-api:$tag")
    Run "7_docker_push_latest" "docker" @("push", "kpo237/cv-chatbot-api:latest")
  }
  Log "TERMINÉ. Sur l'instance EC2, dans le dossier du docker-compose :"
  Log "   docker tag kpo237/cv-chatbot-api:latest kpo237/cv-chatbot-api:avant-vague1"
  Log "   docker compose pull api && docker compose up -d api"
  Log "   docker compose logs --tail 30 api"
}
catch {
  Log ("ERREUR : {0}" -f $_.Exception.Message)
}
