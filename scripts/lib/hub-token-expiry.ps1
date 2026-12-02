# Issue #174 -- advance-expiry warning for the Squad Hub device token.
#
# Pure: takes dates in, returns a status record out. It never reads, takes, or
# prints the token itself -- only the (non-secret) expiry timestamp an operator
# recorded when rotating it. Squad-aca doctor renders the record as a row.
#
# Expiry source, first match wins: SQUAD_HUB_TOKEN_EXPIRES_AT (env), then
# hubTokenExpiresAt in the squad-aca config. Window: SQUAD_HUB_TOKEN_WARN_DAYS
# (env), default 14.
#
# There is deliberately no built-in expiry date: a date baked in here belongs
# to one deployment's token, so it would turn doctor red for every deployment
# without a Hub and for every deployment that has since rotated. Nothing
# recorded is "unknown" with the command that records it.

$script:HubTokenDefaultWarnDays = 14

function Get-HubTokenExpiryStatus {
    param(
        [string]$ExpiresAt,
        [string]$WarnDays,
        [datetime]$Now = [datetime]::UtcNow
    )
    if (-not $ExpiresAt) {
        return [pscustomobject]@{ Status = "unknown"; DaysLeft = $null; Detail = "No Hub device token expiry recorded; if this deployment uses Squad Hub, run 'squad-aca configure --hub-token-expires-at <ISO-8601>' after each rotation" }
    }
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
