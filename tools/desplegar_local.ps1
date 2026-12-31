# Publica site/ en AWS desde este equipo cuando GitHub Actions no esta disponible.
# Hace lo mismo que .github/workflows/deploy.yml: versiona .js/.css con el hash del commit, sube a S3 e invalida CloudFront.
# Diferencias: publica el commit de la rama main (no los cambios sin guardar) y no borra nada en S3.
#
#   .\tools\desplegar_local.ps1 -SoloPreparar   prepara y revisa la copia; no toca AWS
#   .\tools\desplegar_local.ps1 -Ensayo         muestra lo que subiria, sin subirlo
#   .\tools\desplegar_local.ps1                 publica
param([string]$Perfil = 'default', [switch]$SoloPreparar, [switch]$Ensayo)

$ErrorActionPreference = 'Stop'
$raiz = Split-Path $PSScriptRoot -Parent
function Assert-Ok([string]$paso) { if ($LASTEXITCODE -ne 0) { throw "Fallo: $paso (codigo $LASTEXITCODE)" } }

# 1. Copia limpia del commit
$sha = (git -C $raiz rev-parse main).Trim(); Assert-Ok 'leer el commit de main'
$v = $sha.Substring(0, 8)
$tmp = Join-Path $env:TEMP ('portafolio-' + $v + '-' + [guid]::NewGuid().ToString('N').Substring(0, 6))
New-Item -ItemType Directory -Path $tmp | Out-Null
git -C $raiz archive --format=zip -o "$tmp\site.zip" main site; Assert-Ok 'exportar el sitio'
Expand-Archive "$tmp\site.zip" $tmp
$site = Join-Path $tmp 'site'

# 2. Version en las URL de scripts y estilos locales (mismas reglas que deploy.yml)
$utf8 = New-Object System.Text.UTF8Encoding($false)
$reglas = @(
  @('(<script[^>]*\ssrc=")([^":?]+\.js)"', ('$1$2?v=' + $v + '"')),
  @('(<link[^>]*rel="stylesheet"[^>]*\shref=")([^":?]+\.css)"', ('$1$2?v=' + $v + '"')),
  @('(<link[^>]*\shref=")([^":?]+\.css)("[^>]*rel="stylesheet")', ('$1$2?v=' + $v + '$3'))
)
$sinVersion = '<script[^>]*\ssrc="[^":?]+\.js"|<link[^>]*rel="stylesheet"[^>]*href="[^":?]+\.css"|<link[^>]*href="[^":?]+\.css"[^>]*rel="stylesheet"'
$paginas = Get-ChildItem $site -Recurse -Filter *.html
foreach ($f in $paginas) {
  $t = [IO.File]::ReadAllText($f.FullName, $utf8)
  foreach ($r in $reglas) { $t = [regex]::Replace($t, $r[0], $r[1]) }
  if ($t -match $sinVersion) { throw "Script u hoja local sin version en $($f.FullName)" }
  [IO.File]::WriteAllText($f.FullName, $t, $utf8)
}

# 3. Tipos: en Windows la CLI los toma del registro, y con nosniff un .js mal servido deja el sitio sin funcionar
$largo = 'public, max-age=604800'
$corto = 'public, max-age=0, must-revalidate'
$tipos = @(
  @('.woff2', 'font/woff2', $largo), @('.png', 'image/png', $largo), @('.svg', 'image/svg+xml', $largo),
  @('.css', 'text/css', $largo), @('.js', 'text/javascript', $largo),
  @('.json', 'application/json', $corto), @('.pdf', 'application/pdf', $corto),
  @('.xml', 'application/xml', $corto), @('.txt', 'text/plain', $corto),
  @('.html', 'text/html', $corto)   # al final: el HTML referencia todo lo anterior
)
$conocidos = $tipos | ForEach-Object { $_[0] }
$raros = Get-ChildItem $site -Recurse -File | Where-Object { $conocidos -notcontains $_.Extension }
if ($raros) { throw "Extension sin tipo definido: $($raros.Name -join ', ')" }
Write-Host "Copia lista: commit $v, $($paginas.Count) paginas, $((Get-ChildItem $site -Recurse -File).Count) archivos"
Write-Host $site
if ($SoloPreparar) { return }

# 4. Destino, leido del estado de Terraform
$env:AWS_PROFILE = $Perfil
$bucket = terraform "-chdir=$raiz\infra" output -raw bucket_name; Assert-Ok 'leer el bucket'
$dist = terraform "-chdir=$raiz\infra" output -raw distribution_id; Assert-Ok 'leer la distribucion'
$extra = @(); if ($Ensayo) { $extra = @('--dryrun') }
foreach ($t in $tipos) {
  aws s3 cp $site "s3://$bucket" --recursive --exclude '*' --include "*$($t[0])" --content-type $t[1] --cache-control $t[2] --region us-east-1 @extra
  Assert-Ok "subir $($t[0])"
}
if ($Ensayo) { Write-Host 'Ensayo terminado: no se subio nada.'; return }
aws cloudfront create-invalidation --distribution-id $dist --paths '/*' --query Invalidation.Status --output text; Assert-Ok 'invalidar CloudFront'
Write-Host "Publicado el commit $v en https://pabloduque.dev"
Remove-Item $tmp -Recurse -Force
