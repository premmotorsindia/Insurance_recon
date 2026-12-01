# PhonePe / MobiKwik settlement BANK WISE, in place.
# A UPI acquirer that pays into more than one HDFC account (HDFCOD3287, HDFCOD8770 ...) is
# matched only against the terminals whose "Card settlement bank account" in POS terminal
# mapping is the statement's bank account. When no terminal of the acquirer has that field
# filled, matching works exactly as before.
# Touches only PremBankRecMatchingEngine: matchAcquirerSettlement, createAcquirerSettlementJournal
# (replaced only when they are still the original version) and a new method acquirerIsBankWise.
# Run in PowerShell (as Administrator) on the dev box. A backup is written first.

$ErrorActionPreference = 'Stop'
$root   = "K:\AosService\PackagesLocalDirectory\ACX\ACX"
$engine = Join-Path $root "AxClass\PremBankRecMatchingEngine.xml"
if (-not (Test-Path $engine)) { throw "Not found: $engine" }

$tf = (Get-ChildItem "C:\Program Files*\Microsoft Visual Studio" -Recurse -Filter tf.exe -ErrorAction SilentlyContinue | Select-Object -First 1).FullName
if ($tf) {
    $ErrorActionPreference = 'Continue'
    try { & $tf checkout $engine /noprompt 2>&1 | ForEach-Object { "$_" } | Out-Host } catch { Write-Host "tf checkout: $_" }
    $ErrorActionPreference = 'Stop'
}
Set-ItemProperty $engine -Name IsReadOnly -Value $false

$bytes = [IO.File]::ReadAllBytes($engine)
$bom   = ($bytes.Length -ge 3 -and $bytes[0] -eq 0xEF -and $bytes[1] -eq 0xBB -and $bytes[2] -eq 0xBF)
$text  = [Text.Encoding]::UTF8.GetString($bytes)
if ($bom) { $text = $text.Substring(1) }
$nl    = if ($text.Contains("`r`n")) { "`r`n" } else { "`n" }

if ($text.Contains("<Name>acquirerIsBankWise</Name>")) {
    Write-Host "Engine: bank wise PhonePe already there - nothing to do." -ForegroundColor Yellow
    return
}

function Fix-NL([string]$s) { return ($s -replace "`r`n", "`n") -replace "`n", $nl }
function Hash([string]$s) {
    $n = (($s -replace "`r`n", "`n").Trim())
    $b = [Security.Cryptography.SHA256]::Create().ComputeHash([Text.Encoding]::UTF8.GetBytes($n))
    return -join ($b | ForEach-Object { $_.ToString("x2") })
}

$newMatch = @'

    // <summary>
    // PhonePe / MobiKwik settlement: one NEFT a day for all terminals of the acquirer.
    //
    //     Statement bank (HDFC)                  Dr  bank credit
    //     Each terminal's settlement bank        Cr  its share of the day's net
    // </summary>
    // <remarks>
    // The rows of the credit date are tried first (PhonePe pays T+1 and the import dates
    // the rows that way; MobiKwik rows carry their payout date). When those do not add up,
    // every unpaid row up to that date is tried, so days paid together still match.
    // These files carry no MSF, so the day's net is the gross.
    //
    // Bank wise: when any terminal of the acquirer has "Card settlement bank account" filled
    // in POS terminal mapping, the acquirer pays into more than one HDFC account, so only the
    // terminals mapped to THIS statement's bank account are taken. When none is filled the
    // acquirer is matched across all its terminals, exactly as before.
    // </remarks>
    // <returns>false when the narration names no UPI acquirer; true when handled.</returns>
    private boolean matchAcquirerSettlement(PremBankStmtStaging _staging)
    {
        PremPOSSettlementStaging    pos, posUpdate;
        PremPOSTerminalMap          terminalMap;
        PremBankRecParameters       params    = PremBankRecParameters::find();
        PremPOSProvider             acquirer  = PremBankRecHelper::upiAcquirerFromNarration(_staging.PremDescription);
        TransDate                   txnDate   = DateTimeUtil::date(_staging.TxnDateTime);
        AmountCur                   tolerance = params.AmountTolerance ? params.AmountTolerance : 1.00;
        BankAccountID               stmtBank  = _staging.BankAccountId;
        AmountMST                   dayTotal, cumulativeTotal;
        boolean                     cumulative, bankWise;
        LedgerJournalId             journalNum;

        if (acquirer == PremPOSProvider::PineLabs || _staging.CreditDebitFlag != PremCDFlag::Credit)
        {
            return false;
        }

        bankWise = this.acquirerIsBankWise(acquirer);

        // notexists join: with bankWise off its condition is never true, so no row is dropped.
        select sum(NetSettlement) from pos
            where pos.Provider       == acquirer
               && pos.SettlementDate == txnDate
               && pos.RecordType     == PremPOSRecordType::Sale
               && pos.Reconciled     == NoYes::No
            notexists join terminalMap
                where terminalMap.TerminalId                == pos.TerminalId
                   && bankWise
                   && terminalMap.CardSettlementBankAccount != stmtBank;

        dayTotal = pos.NetSettlement;

        if (!dayTotal || abs(dayTotal - _staging.Amount) > tolerance)
        {
            select sum(NetSettlement) from pos
                where pos.Provider       == acquirer
                   && pos.SettlementDate <= txnDate
                   && pos.RecordType     == PremPOSRecordType::Sale
                   && pos.Reconciled     == NoYes::No
                notexists join terminalMap
                    where terminalMap.TerminalId                == pos.TerminalId
                       && bankWise
                       && terminalMap.CardSettlementBankAccount != stmtBank;

            cumulativeTotal = pos.NetSettlement;

            if (!cumulativeTotal || abs(cumulativeTotal - _staging.Amount) > tolerance)
            {
                _staging.markManual(strFmt(
                    "%1 settlement of %2: unpaid %1 rows for %3 total %4 (all unpaid up to that date %5)%6. "
                    + "Import the %1 statement for that day, or check for missing / extra rows.",
                    acquirer, _staging.Amount, txnDate, dayTotal, cumulativeTotal,
                    bankWise ? strFmt(" for terminals with card settlement bank %1", stmtBank) : ''));
                this.manualQueued++;
                return true;
            }

            cumulative = true;
        }

        // Every terminal must be mapped, otherwise its share has no account to credit.
        select firstonly TerminalId from pos
            where pos.Provider      == acquirer
               && pos.RecordType    == PremPOSRecordType::Sale
               && pos.Reconciled    == NoYes::No
               && pos.BankAccountId == ''
               && ((!cumulative && pos.SettlementDate == txnDate)
                || (cumulative  && pos.SettlementDate <= txnDate))
            notexists join terminalMap
                where terminalMap.TerminalId                == pos.TerminalId
                   && bankWise
                   && terminalMap.CardSettlementBankAccount != stmtBank;

        if (pos.TerminalId)
        {
            _staging.markManual(strFmt(
                "%1 terminal %2 has no settlement bank account in POS terminal mapping. Map it, "
                + "re-import the %1 statement, then reclassify this line.", acquirer, pos.TerminalId));
            this.manualQueued++;
            return true;
        }

        journalNum = this.createAcquirerSettlementJournal(_staging, acquirer, txnDate, cumulative,
            strFmt("%1 settlement - %2", acquirer, txnDate), bankWise);

        if (!journalNum)
        {
            _staging.markManual(strFmt("%1 settlement: journal could not be created", acquirer));
            this.manualQueued++;
            return true;
        }

        update_recordset posUpdate
            setting Reconciled           = NoYes::Yes,
                    ReconciledStagingId  = _staging.RecId,
                    SettlementJournalNum = journalNum,
                    MSFPosted            = NoYes::Yes,
                    MSFJournalNum        = journalNum
            where posUpdate.Provider   == acquirer
               && posUpdate.RecordType == PremPOSRecordType::Sale
               && posUpdate.Reconciled == NoYes::No
               && ((!cumulative && posUpdate.SettlementDate == txnDate)
                || (cumulative  && posUpdate.SettlementDate <= txnDate))
            notexists join terminalMap
                where terminalMap.TerminalId                == posUpdate.TerminalId
                   && bankWise
                   && terminalMap.CardSettlementBankAccount != stmtBank;

        _staging.MatchedRefId      = enum2Str(acquirer);
        _staging.MatchedJournalNum = journalNum;
        _staging.MappingType       = PremMappingType::POSTOBANKMAPPING;
        _staging.markReconciled(0, strFmt("%1 settlement matched: %2 totalling %3",
            acquirer, txnDate, cumulative ? cumulativeTotal : dayTotal));
        this.autoPosted++;

        return true;
    }

'@
$newJournal = @'

    // <summary>
    // Bank Dr for the credit, and one Cr per settlement bank of the acquirer's terminals.
    // A paisa of rounding between the bank and the file goes to the last credit line, so
    // the voucher always balances. Bank wise: only the terminals mapped to the statement's
    // bank account (see matchAcquirerSettlement).
    // </summary>
    private LedgerJournalId createAcquirerSettlementJournal(
        PremBankStmtStaging _staging,
        PremPOSProvider     _acquirer,
        TransDate           _settlementDate,
        boolean             _cumulative,
        str                 _narration,
        boolean             _bankWise = false)
    {
        PremPOSSettlementStaging    pos;
        PremPOSTerminalMap          terminalMap;
        PremBankRecParameters       params = PremBankRecParameters::find();
        LedgerJournalTable          journalTable;
        Voucher                     voucher;
        container                   credits;
        BankAccountID               clearingBank;
        AmountMST                   credited, share;
        int                         i;

        if (!params.BankJournalName)
        {
            error("No Bank journal name configured in Bank Reconciliation Parameters.");
            return '';
        }

        while select sum(NetSettlement) from pos
            group by BankAccountId
            where pos.Provider   == _acquirer
               && pos.RecordType == PremPOSRecordType::Sale
               && pos.Reconciled == NoYes::No
               && ((!_cumulative && pos.SettlementDate == _settlementDate)
                || (_cumulative  && pos.SettlementDate <= _settlementDate))
            notexists join terminalMap
                where terminalMap.TerminalId                == pos.TerminalId
                   && _bankWise
                   && terminalMap.CardSettlementBankAccount != _staging.BankAccountId
        {
            credits += [[pos.BankAccountId, pos.NetSettlement]];
        }

        if (!conLen(credits))
        {
            return '';
        }

        journalTable.clear();
        journalTable.initValue();
        journalTable.JournalName = params.BankJournalName;
        journalTable.insert();

        voucher = PremBankRecHelper::nextJournalVoucher(journalTable);

        this.addUPISettlementLine(journalTable, voucher, _staging, LedgerJournalACType::Bank,
            _staging.BankAccountId, 0, _staging.Amount, _narration);

        for (i = 1; i <= conLen(credits); i++)
        {
            [clearingBank, share] = conPeek(credits, i);

            if (i == conLen(credits))
            {
                share = _staging.Amount - credited;
            }

            credited += share;

            this.addUPISettlementLine(journalTable, voucher, _staging, LedgerJournalACType::Bank,
                clearingBank, 0, -share, _narration);
        }

        // One debit line and one credit line instead of an offset account on one line.
        this.splitOffsetLines(journalTable);

        LedgerJournalCheckPost::newLedgerJournalTable(journalTable, NoYes::Yes).run();

        return journalTable.JournalNum;
    }

'@
$newIsBankWise = @'

    // <summary>
    // True when any terminal of the acquirer has "Card settlement bank account" filled in POS
    // terminal mapping: its credits then land in more than one HDFC account and the
    // settlement is matched bank wise. False keeps the old all-terminals matching.
    // </summary>
    private boolean acquirerIsBankWise(PremPOSProvider _acquirer)
    {
        PremPOSTerminalMap       terminalMap;
        PremPOSSettlementStaging pos;

        select firstonly RecId from terminalMap
            where terminalMap.CardSettlementBankAccount != ''
            exists join pos
                where pos.TerminalId == terminalMap.TerminalId
                   && pos.Provider   == _acquirer;

        return terminalMap.RecId != 0;
    }

'@

$methods = @(
    @{ Name = 'matchAcquirerSettlement';         Hash = '9589d72016547e4aa37d0290816a6d49bf9bd33d53a12d86b542e3accaf29631'; New = $newMatch },
    @{ Name = 'createAcquirerSettlementJournal'; Hash = 'de17061ec52770d8d394bfefd870cea19d09b103905262674a46347b75039f13'; New = $newJournal }
)

foreach ($m in $methods) {
    $rx = [regex]::Match($text, '(?s)<Name>' + $m.Name + '</Name>\s*<Source><!\[CDATA\[(.*?)\]\]></Source>')
    if (-not $rx.Success) { throw "Method $($m.Name) not found - file NOT changed." }
    if ((Hash $rx.Groups[1].Value) -ne $m.Hash) {
        throw "Method $($m.Name) is different from the version this script expects (changed on your box). File NOT changed - send that method and it will be merged by hand."
    }
}

$stamp = Get-Date -Format "yyyyMMdd_HHmmss"
Copy-Item $engine "$engine.$stamp.bak"
Write-Host "Backup: $engine.$stamp.bak" -ForegroundColor DarkGray

foreach ($m in $methods) {
    $rx = [regex]::Match($text, '(?s)<Name>' + $m.Name + '</Name>\s*<Source><!\[CDATA\[(.*?)\]\]></Source>')
    $g  = $rx.Groups[1]
    $text = $text.Substring(0, $g.Index) + (Fix-NL $m.New) + $text.Substring($g.Index + $g.Length)
    Write-Host "Engine: $($m.Name) updated." -ForegroundColor Green
}

$at = $text.IndexOf('<Name>createAcquirerSettlementJournal</Name>')
$methodStart = $text.LastIndexOf('<Method>', $at)
$lineStart   = $text.LastIndexOf("`n", $methodStart) + 1
$indent      = $text.Substring($lineStart, $methodStart - $lineStart)
$end         = $text.IndexOf('</Method>', $at) + '</Method>'.Length
$block = $nl + $indent + '<Method>' + $nl + $indent + "`t<Name>acquirerIsBankWise</Name>" + $nl +
         $indent + "`t<Source><![CDATA[" + (Fix-NL $newIsBankWise) + "]]></Source>" + $nl + $indent + '</Method>'
$text = $text.Insert($end, $block)
Write-Host "Engine: acquirerIsBankWise added." -ForegroundColor Green

try { [xml]$null = $text } catch { throw "XML check failed - file NOT written. $_" }
[IO.File]::WriteAllText($engine, $text, (New-Object System.Text.UTF8Encoding($bom)))
Write-Host "Done. Next: build ACX in Visual Studio, fill 'Card settlement bank account' for EVERY PhonePe terminal, then Reclassify + Run Matching." -ForegroundColor Cyan
