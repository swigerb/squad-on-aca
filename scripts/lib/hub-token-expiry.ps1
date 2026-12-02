# Issue #174 -- advance-expiry warning for the Squad Hub device token.
#
# Pure: takes dates in, returns a status record out. It never reads, takes, or
# prints the token itself -- only the (non-secret) expiry timestamp an operator
# recorded when rotating it. Squad-aca doctor renders the record as a row.
#
# Expiry source, first match wins: SQUAD_HUB_TOKEN_EXPIRES_AT (env), then
# hubTokenExpiresAt in the squad-aca config, then the default below. Window:
# SQUAD_HUB_TOKEN_WARN_DAYS (env), default 14.

$script:HubTokenDefaultExpiresAt = "2027-01-01T20:59:00Z"
$script:HubTokenDefaultWarnDays = 14

function Get-HubTokenExpiryStatus {
    param(
        [string]$ExpiresAt,
        [string]$WarnDays,
        [datetime]$Now = [datetime]::UtcNow
    )
    if (-not $ExpiresAt) { $ExpiresAt = $script:HubTokenDefaultExpiresAt }
    $window = $script:HubTokenDefaultWarnDays
    if ($WarnDays) {
        $parsedDays = 0
        if (-not [int]::TryParse($WarnDays, [ref]$parsedDays) -or $parsedDays -lt 0) {
            return [pscustomobject]@{ Status = "unknown"; DaysLeft = $null; Detail = "Hub token warning window '$WarnDays' is not a non-negative number of days" }
        }
        $window = $parsedDays
    }
    $expiry = [datetimeoffset]::MinValue
    $styles = [System.Globalization.DateTimeStyles]::AssumeUniversal
    if (-not [datetimeoffset]::TryParse($ExpiresAt, [System.Globalization.CultureInfo]::InvariantCulture, $styles, [ref]$expiry)) {
        return [pscustomobject]@{ Status = "unknown"; DaysLeft = $null; Detail = "Hub token expiry '$ExpiresAt' is not a readable ISO-8601 date" }
    }
    $expiryUtc = $expiry.UtcDateTime
    $nowUtc = $Now.ToUniversalTime()
    $daysLeft = [math]::Floor(($expiryUtc - $nowUtc).TotalDays)
    $stamp = $expiryUtc.ToString("yyyy-MM-dd HH:mm 'UTC'")
    if ($expiryUtc -le $nowUtc) {
        return [pscustomobject]@{ Status = "failed"; DaysLeft = $daysLeft; Detail = "Hub device token EXPIRED at $stamp; rotate it now (watch app, session job, Ralph job)" }
    }
    if (($expiryUtc - $nowUtc).TotalDays -le $window) {
        return [pscustomobject]@{ Status = "failed"; DaysLeft = $daysLeft; Detail = "Hub device token expires at $stamp ($daysLeft day(s) left, window $window); rotate it (watch app, session job, Ralph job)" }
    }
    return [pscustomobject]@{ Status = "ok"; DaysLeft = $daysLeft; Detail = "Hub device token expires at $stamp ($daysLeft day(s) left, warns inside $window)" }
}
