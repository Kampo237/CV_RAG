<#
  Vague 1, étape 4 — teste le backend sur la branche Neon maj-2026-12, puis remet le .env d'origine.

  Usage (dossier FastAPIProject) :
    powershell -ExecutionPolicy Bypass -File scripts\vague1_branche.ps1 -BranchHost "ep-xxxx-xxxx-xxxxxxxx...neon.tech"

  -BranchHost : l'hôte de la branche maj-2026-12 (console Neon > Connect > branche maj-2026-12),
                seulement la partie « ep-…neon.tech », sans mot de passe.

  Ce que fait le script :
    1. sauvegarde .env en .env.main ;
    2. remplace l'identifiant de l'endpoint de production par celui de la branche, partout dans .env
       (DATABASE_URL et DB_HOST), puis vérifie qu'il ne reste plus aucune trace de la production ;
    3. reconstruit le cache RAG sur la branche (aperçu, --apply, --check) ;
    4. lance les contrôles déterministes (run_scenarios) ;
    5. démarre l'API en local, pose 5 questions au chat, arrête l'API ;
    6. remet TOUJOURS le .env d'origine à la fin, même en cas d'erreur.
  Les résultats vont dans .vague1_logs\ (aucun secret n'y est écrit).
#>
param(
  [Parameter(Mandatory = $true)][string]$BranchHost,
  [switch]$SkipCache,                      # saute la reconstruction du cache et run_scenarios (déjà faits)
  [ValidateSet("", "low", "medium", "high")][string]$AgentEffort = ""   # effort de l'agent pour ce test
)

$ErrorActionPreference = "Stop"
$root = Split-Path -Parent $PSScriptRoot
Set-Location $root
$py = Join-Path $root ".venv\Scripts\python.exe"
$logs = Join-Path $root ".vague1_logs"
New-Item -ItemType Directory -Force -Path $logs | Out-Null
$utf8 = New-Object System.Text.UTF8Encoding($false)   # sans BOM : python-dotenv le lit mal
# Python sous Windows écrit en cp1252 quand sa sortie est redirigée : il plantait sur « ✓ », « → »…
$env:PYTHONIOENCODING = "utf-8"
$env:PYTHONUTF8 = "1"
function Log($msg) { $line = "[{0}] {1}" -f (Get-Date -Format "HH:mm:ss"), $msg; Write-Host $line; Add-Content -Path "$logs\resume.txt" -Value $line -Encoding UTF8 }
function Run($name, [string[]]$pyArgs) {
  Log "→ $name"
  # Les sorties de Python (stdout ET stderr) vont dans le fichier, sans que PowerShell
  # transforme la première ligne d'erreur en exception (ce qui perdait le message).
  $out = Join-Path $logs "$name.txt"
  $err = Join-Path $logs "$name.err.txt"
  $proc = Start-Process -FilePath $py -ArgumentList $pyArgs -NoNewWindow -PassThru `
          -RedirectStandardOutput $out -RedirectStandardError $err
  $null = $proc.Handle          # sans ça, PowerShell 5.1 renvoie parfois un ExitCode vide
  $proc.WaitForExit()
  $code = $proc.ExitCode
  if ((Test-Path $err) -and (Get-Item $err).Length -gt 0) { Add-Content -Path $out -Value (Get-Content $err -Raw -Encoding UTF8) -Encoding UTF8 }
  Remove-Item $err -Force -ErrorAction SilentlyContinue
  Log ("  code de sortie : {0}" -f $code)
  if ($code -ne 0) {
    Get-Content $out -Tail 25 -Encoding UTF8 | ForEach-Object { Log "  | $_" }
    throw "$name a échoué (détail ci-dessus et dans $name.txt)"
  }
}

if (Test-Path "$logs\resume.txt") {
  $arch = Join-Path $logs ("essai_" + (Get-Date -Format "yyyyMMdd_HHmmss"))
  New-Item -ItemType Directory -Force -Path $arch | Out-Null
  Get-ChildItem $logs -File | Move-Item -Destination $arch
}
if (-not (Test-Path $py)) { throw "Introuvable : $py (crée le .venv d'abord)" }

$envPath = Join-Path $root ".env"
$backup = Join-Path $root ".env.main"
$original = [IO.File]::ReadAllText($envPath, $utf8)
$epPattern = 'ep-[a-z0-9]+-[a-z0-9]+-[a-z0-9]+'

$prodHost = ($original -split "`r?`n" | Where-Object { $_ -match '^\s*DB_HOST\s*=' } | Select-Object -First 1) -replace '^\s*DB_HOST\s*=\s*', '' -replace '["'']', ''
$prodEp = [regex]::Match($prodHost, $epPattern).Value
$branchEp = [regex]::Match($BranchHost, $epPattern).Value
if (-not $prodEp) { throw "Identifiant d'endpoint introuvable dans DB_HOST du .env" }
if (-not $branchEp) { throw "-BranchHost ne contient pas d'identifiant ep-… valide" }
if ($prodEp -eq $branchEp) { throw "La branche et la production ont le même endpoint : mauvais hôte collé ?" }

try {
  [IO.File]::WriteAllText($backup, $original, $utf8)
  Log ".env sauvegardé en .env.main"

  $patched = $original.Replace($prodEp, $branchEp)
  [IO.File]::WriteAllText($envPath, $patched, $utf8)
  $check = [IO.File]::ReadAllText($envPath, $utf8)
  if ($check.Contains($prodEp)) { throw "L'endpoint de production est encore présent dans .env" }
  $dbUrl = ($check -split "`r?`n" | Where-Object { $_ -match '^\s*DATABASE_URL\s*=' }) -join ''
  $dbHost = ($check -split "`r?`n" | Where-Object { $_ -match '^\s*DB_HOST\s*=' }) -join ''
  if (-not ($dbUrl.Contains($branchEp) -and $dbHost.Contains($branchEp))) { throw "DATABASE_URL ou DB_HOST ne pointe pas sur la branche" }
  Log "OK : DATABASE_URL et DB_HOST pointent sur la branche ($branchEp)"

  if ($SkipCache) {
    Log "Cache et run_scenarios sautés (-SkipCache)"
  } else {
    Run "1_cache_apercu"  @("-m", "app.rebuild_knowledge_cache")
    Run "2_cache_apply"   @("-m", "app.rebuild_knowledge_cache", "--apply")
    Run "3_cache_check"   @("-m", "app.rebuild_knowledge_cache", "--check")
    Run "4_run_scenarios" @("-m", "app.evaluation.run_scenarios")
  }
  if ($AgentEffort) { $env:AGENT_EFFORT = $AgentEffort; Log "Effort de l'agent pour ce test : $AgentEffort" }

  Log "→ démarrage de l'API locale (port 8001)"
  $api = Start-Process -FilePath $py -ArgumentList "-m", "uvicorn", "app.main:app", "--port", "8001" `
         -RedirectStandardOutput "$logs\5_api_out.txt" -RedirectStandardError "$logs\5_api_err.txt" `
         -WindowStyle Hidden -PassThru
  try {
    $ready = $false
    for ($i = 0; $i -lt 60; $i++) {
      Start-Sleep -Seconds 1
      try { if ((Invoke-WebRequest -UseBasicParsing "http://127.0.0.1:8001/docs" -TimeoutSec 2).StatusCode -eq 200) { $ready = $true; break } } catch {}
    }
    if (-not $ready) { throw "L'API locale n'a pas démarré (voir 5_api_err.txt)" }
    Log "  API prête"

    $questions = @(
      "Où travailles-tu en ce moment ?",
      "Tu travailles encore chez Globatech ?",
      "As-tu la certification PL-900 ?",
      "Quel poste recherches-tu ?",
      "Pourquoi devrais-je travailler avec toi ?"
    )
    $n = 0
    foreach ($q in $questions) {
      $n++
      $body = @{ question = $q; session_id = "test-vague1-$n-$(Get-Random)"; context = @{ theme = "dark"; path = "/" } } | ConvertTo-Json -Compress
      $tmp = Join-Path $logs "q$n.json"
      [IO.File]::WriteAllText($tmp, $body, $utf8)
      $sw = [Diagnostics.Stopwatch]::StartNew()
      & curl.exe -s -N -X POST "http://127.0.0.1:8001/chat/" -H "Content-Type: application/json; charset=utf-8" --data-binary "@$tmp" -o "$logs\6_reponse_$n.txt"
      $sw.Stop()
      Remove-Item $tmp -Force
      Log ("  Q{0} ({1:N1} s au total) : {2}" -f $n, $sw.Elapsed.TotalSeconds, $q)
    }
  }
  finally {
    if ($api -and -not $api.HasExited) { Stop-Process -Id $api.Id -Force }
    Log "  API arrêtée"
  }
  Log "TERMINÉ — résultats dans .vague1_logs\"
}
catch {
  Log ("ERREUR : {0}" -f $_.Exception.Message)
}
finally {
  [IO.File]::WriteAllText($envPath, $original, $utf8)
  Log ".env d'origine (production) remis en place"
}
