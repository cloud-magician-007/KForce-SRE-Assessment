# Timer: writes a file with a random 20-digit number to the storage account.
# Schedule: the RANDOM_NUMBER_SCHEDULE app setting (NCRONTAB), in the WEBSITE_TIME_ZONE time zone.
# Same module as the laptop script (scripts/New-RandomNumberFile.ps1); only the token differs.
param($Timer)

Import-Module (Join-Path $PSScriptRoot '../Modules/RandomNumber/RandomNumber.psm1')

$token = Get-ManagedIdentityToken -Resource 'https://storage.azure.com/' -ClientId $env:AZURE_CLIENT_ID
$file = New-RandomNumberFile -StorageAccountName $env:RANDOM_NUMBER_STORAGE_ACCOUNT `
    -ContainerName $env:RANDOM_NUMBER_CONTAINER -Source 'function' -AccessToken $token

$note = if ($Timer.IsPastDue) { ' (run was past due)' } else { '' }
Write-Information "random-number: wrote $($file.BlobName) number=$($file.Number)$note" -InformationAction Continue
