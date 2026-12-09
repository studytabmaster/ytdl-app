param(
    [string]$RepoUrl = "",
    [string]$Branch = "main"
)

$ErrorActionPreference = "Continue"

function Fail([string]$Message) {
    Write-Host ""
    Write-Host $Message -ForegroundColor Yellow
    exit 1
}

if (-not (Get-Command git -ErrorAction SilentlyContinue)) {
    Fail "git is required. Install Git for Windows and try again."
}

if (-not (Test-Path ".git")) {
    git init -b $Branch 2>$null | Out-Null
    if ($LASTEXITCODE -ne 0) {
        git init 2>$null | Out-Null
        git checkout -b $Branch 2>$null | Out-Null
    }
    Write-Host "Initialized git repository."
}

$currentBranch = (git symbolic-ref --short HEAD 2>$null)
if (-not $currentBranch) {
    git checkout -b $Branch 2>$null | Out-Null
    $currentBranch = $Branch
}

if (-not (git config user.name 2>$null)) {
    git config user.name "ytdl-app"
}
if (-not (git config user.email 2>$null)) {
    git config user.email "ytdl-app@users.noreply.github.com"
}

git add -A
$pending = git status --porcelain
if ($pending) {
    git commit -m "Deploy to Render" | Out-Null
    Write-Host "Committed changes."
}

if (-not $RepoUrl) {
    $remotes = @(git remote 2>$null)
    if ($remotes -contains "origin") {
        $RepoUrl = (git remote get-url origin 2>$null)
    }
}

if (-not $RepoUrl) {
    Write-Host ""
    Write-Host "GitHub repository URL is required." -ForegroundColor Yellow
    Write-Host "1. Create an empty repository on GitHub (no README, no .gitignore)."
    Write-Host "2. Run this script again with -RepoUrl, for example:"
    Write-Host "   .\deploy-render.ps1 -RepoUrl https://github.com/USER/REPO.git"
    exit 1
}

$RepoUrl = $RepoUrl.Trim()
if ($RepoUrl -match '^git@github\.com:(.+?)(\.git)?$') {
    $RepoUrl = "https://github.com/" + $matches[1]
}
$RepoUrl = $RepoUrl -replace '\.git$', ''

if ($RepoUrl -notmatch '^https://github\.com/[^/]+/[^/]+$') {
    Fail "Please pass a GitHub repository URL like https://github.com/USER/REPO.git"
}

$existingRemotes = @(git remote 2>$null)
if ($existingRemotes -contains "origin") {
    git remote set-url origin "$RepoUrl.git"
} else {
    git remote add origin "$RepoUrl.git"
}

git push -u origin $currentBranch
if ($LASTEXITCODE -ne 0) {
    Fail "git push failed. Check your GitHub credentials and repository URL."
}

$deployUrl = "https://render.com/deploy?repo=$RepoUrl"
Write-Host ""
Write-Host "Render Blueprint URL:" -ForegroundColor Green
Write-Host $deployUrl
Write-Host ""
Write-Host "Opening the browser. Sign in to Render, review render.yaml, then click Apply."
Start-Process $deployUrl
