#!/usr/bin/env python3
from __future__ import annotations

import argparse
import csv
import json
import logging
import os
import shutil
import subprocess
import time
import urllib.error
import urllib.request
from datetime import UTC, datetime
from pathlib import Path

_API_BASE = 'https://api.monobank.ua'
_DATA_DIR = Path.home() / '.local/share/monobank'
_CSV_PATH = _DATA_DIR / 'monobank.csv'
_CURSOR_PATH = _DATA_DIR / 'backfill.json'
_ENV_FILE = Path.home() / '.config/monobank.env'

# Monobank allows 1 req / 60s per token and max 31d + 1h / 500 items per call.
_RATE_LIMIT_S = 61.0
_CHUNK_S = 30 * 86400
_MAX_ITEMS = 500
_EMPTY_STREAK_LIMIT = 12
_BACKFILL_SINCE = int(datetime(2017, 11, 1, tzinfo=UTC).timestamp())
_RETRY_429_S = 65.0
_MAX_429_RETRIES = 3

_HEADER = [
    'id',
    'time',
    'account',
    'currency',
    'description',
    'comment',
    'counter_name',
    'mcc',
    'original_mcc',
    'hold',
    'amount',
    'operation_amount',
    'operation_currency',
    'rate',
    'commission',
    'cashback',
    'balance',
    'receipt_id',
]

# Active ISO 4217 numeric -> alpha-3 codes.
_ISO_4217 = (
    '8:ALL 12:DZD 32:ARS 36:AUD 44:BSD 48:BHD 50:BDT 51:AMD 52:BBD 60:BMD '
    '64:BTN 68:BOB 72:BWP 84:BZD 90:SBD 96:BND 104:MMK 108:BIF 116:KHR '
    '124:CAD 132:CVE 136:KYD 144:LKR 152:CLP 156:CNY 170:COP 174:KMF 188:CRC '
    '191:HRK 192:CUP 203:CZK 208:DKK 214:DOP 222:SVC 230:ETB 232:ERN 238:FKP '
    '242:FJD 262:DJF 270:GMD 292:GIP 320:GTQ 324:GNF 328:GYD 332:HTG 340:HNL '
    '344:HKD 348:HUF 352:ISK 356:INR 360:IDR 364:IRR 368:IQD 376:ILS 388:JMD '
    '392:JPY 398:KZT 400:JOD 404:KES 408:KPW 410:KRW 414:KWD 417:KGS 418:LAK '
    '422:LBP 426:LSL 430:LRD 434:LYD 446:MOP 454:MWK 458:MYR 462:MVR 480:MUR '
    '484:MXN 496:MNT 498:MDL 504:MAD 512:OMR 516:NAD 524:NPR 532:ANG 533:AWG '
    '548:VUV 554:NZD 558:NIO 566:NGN 578:NOK 586:PKR 590:PAB 598:PGK 600:PYG '
    '604:PEN 608:PHP 634:QAR 643:RUB 646:RWF 654:SHP 682:SAR 690:SCR 694:SLE '
    '702:SGD 704:VND 706:SOS 710:ZAR 728:SSP 748:SZL 752:SEK 756:CHF 760:SYP '
    '764:THB 776:TOP 780:TTD 784:AED 788:TND 800:UGX 807:MKD 818:EGP 826:GBP '
    '834:TZS 840:USD 858:UYU 860:UZS 882:WST 886:YER 901:TWD 925:SLE 926:VED '
    '928:VES 929:MRU 930:STN 932:ZWL 933:BYN 934:TMT 936:GHS 938:SDG 941:RSD '
    '943:MZN 944:AZN 946:RON 949:TRY 950:XAF 951:XCD 952:XOF 953:XPF 967:ZMW '
    '968:SRD 969:MGA 971:AFN 972:TJS 973:AOA 975:BGN 976:CDF 977:BAM 978:EUR '
    '980:UAH 981:GEL 985:PLN 986:BRL'
)
_CURRENCIES: dict[int, str] = {
    int(k): v for pair in _ISO_4217.split() for k, v in [pair.split(':')]
}

_log = logging.getLogger('monobank-sync')


class _Client:
    def __init__(self, token: str) -> None:
        self._token = token
        self._last_call: float | None = None

    def get(self, path: str) -> object:
        url = f'{_API_BASE}{path}'
        for attempt in range(_MAX_429_RETRIES + 1):
            req = urllib.request.Request(url, headers={'X-Token': self._token})
            try:
                with urllib.request.urlopen(req, timeout=30) as resp:
                    return json.loads(resp.read().decode('utf-8'))
            except urllib.error.HTTPError as exc:
                if exc.code == 429 and attempt < _MAX_429_RETRIES:
                    _log.warning(
                        '429 on %s; sleeping %.0fs', path, _RETRY_429_S
                    )
                    time.sleep(_RETRY_429_S)
                    continue
                raise
        raise RuntimeError(f'Exhausted retries for {path}')

    def statement(
        self, account_id: str, start: int, end: int
    ) -> list[dict[str, object]]:
        if self._last_call is not None:
            wait = _RATE_LIMIT_S - (time.monotonic() - self._last_call)
            if wait > 0:
                time.sleep(wait)
        self._last_call = time.monotonic()

        raw = self.get(f'/personal/statement/{account_id}/{start}/{end}')
        if not isinstance(raw, list):
            raise TypeError(f'Unexpected statement payload for {account_id}')
        items: list[dict[str, object]] = raw
        if len(items) >= _MAX_ITEMS and end - start > 1:
            mid = (start + end) // 2
            return self.statement(account_id, mid + 1, end) + self.statement(
                account_id, start, mid
            )
        return items


def _load_token() -> str:
    token = os.environ.get('MONOBANK_TOKEN', '').strip()
    if not token and _ENV_FILE.exists():
        for line in _ENV_FILE.read_text(encoding='utf-8').splitlines():
            key, sep, val = line.partition('=')
            if sep and key.strip() == 'MONOBANK_TOKEN':
                token = val.strip().strip('"').strip("'")
    if not token:
        raise SystemExit(f'MONOBANK_TOKEN not set in env or {_ENV_FILE}')
    return token


def _tx_int(tx: dict[str, object], key: str, default: int = 0) -> int:
    val = tx.get(key, default)
    if not isinstance(val, int):
        raise TypeError(f'Expected int for {key}, got {type(val).__name__}')
    return val


def _format_row(
    account: str, currency: str, code: int, tx: dict[str, object]
) -> list[str]:
    dt = datetime.fromtimestamp(_tx_int(tx, 'time'), tz=UTC)
    amt = _tx_int(tx, 'amount')
    op_amt = _tx_int(tx, 'operationAmount')
    op_code = _tx_int(tx, 'currencyCode')
    rate = '' if op_code == code or amt == 0 else f'{abs(op_amt / amt):.4f}'
    comm = _tx_int(tx, 'commissionRate')
    cb = _tx_int(tx, 'cashbackAmount')
    orig_mcc = tx.get('originalMcc')
    return [
        str(tx['id']),
        dt.strftime('%Y-%m-%dT%H:%M:%SZ'),
        account,
        currency,
        str(tx.get('description', '')),
        str(tx.get('comment', '')),
        str(tx.get('counterName', '')),
        str(_tx_int(tx, 'mcc')),
        '' if orig_mcc is None else str(orig_mcc),
        'true' if tx.get('hold') else 'false',
        f'{amt / 100:.2f}',
        f'{op_amt / 100:.2f}',
        _CURRENCIES.get(op_code, str(op_code)),
        rate,
        '' if comm == 0 else f'{comm / 100:.2f}',
        '' if cb == 0 else f'{cb / 100:.2f}',
        f'{_tx_int(tx, "balance") / 100:.2f}',
        str(tx.get('receiptId', '')),
    ]


def _load_csv() -> dict[str, list[str]]:
    if not _CSV_PATH.exists():
        return {}
    with _CSV_PATH.open('r', encoding='utf-8', newline='') as f:
        reader = csv.reader(f)
        header = next(reader, None)
        if header is not None and header != _HEADER:
            raise ValueError(f'Unexpected CSV header in {_CSV_PATH}')
        return {row[0]: row for row in reader if row}


def _save_csv(rows: dict[str, list[str]]) -> None:
    _CSV_PATH.parent.mkdir(parents=True, exist_ok=True)
    tmp = _CSV_PATH.with_suffix('.csv.tmp')
    ordered = sorted(rows.values(), key=lambda r: (r[1], r[0]))
    with tmp.open('w', encoding='utf-8', newline='') as f:
        writer = csv.writer(f)
        writer.writerow(_HEADER)
        writer.writerows(ordered)
    tmp.replace(_CSV_PATH)


def _load_cursors() -> dict[str, int | str]:
    if not _CURSOR_PATH.exists():
        return {}
    data = json.loads(_CURSOR_PATH.read_text(encoding='utf-8'))
    if not isinstance(data, dict):
        raise TypeError(f'Invalid cursor file {_CURSOR_PATH}')
    return data


def _save_cursors(cursors: dict[str, int | str]) -> None:
    _CURSOR_PATH.parent.mkdir(parents=True, exist_ok=True)
    tmp = _CURSOR_PATH.with_suffix('.json.tmp')
    tmp.write_text(json.dumps(cursors), encoding='utf-8')
    tmp.replace(_CURSOR_PATH)


def _sync_account(
    client: _Client,
    account_id: str,
    account: str,
    currency: str,
    code: int,
    rows: dict[str, list[str]],
    cursors: dict[str, int | str],
    *,
    backfill: bool,
    now: int,
) -> None:
    if backfill and cursors.get(account_id) == 'done':
        return

    saved = cursors.get(account_id)
    cursor = saved if backfill and isinstance(saved, int) else now
    stop_at = _BACKFILL_SINCE if backfill else now - _CHUNK_S
    empty_streak = 0

    while cursor > stop_at:
        chunk_start = max(stop_at, cursor - _CHUNK_S)
        try:
            items = client.statement(account_id, chunk_start, cursor)
        except urllib.error.HTTPError as exc:
            if (
                backfill
                and exc.code == 400
                and b'out of bounds' in exc.read().lower()
            ):
                _log.info('%s/%s: reached start of history', account, currency)
                break
            raise
        before = len(rows)
        for item in items:
            rows[str(item['id'])] = _format_row(account, currency, code, item)
        _save_csv(rows)
        if backfill:
            cursors[account_id] = chunk_start
            _save_cursors(cursors)

        _log.info(
            '%s/%s [%s..%s]: %d fetched, %d new',
            account,
            currency,
            datetime.fromtimestamp(chunk_start, tz=UTC).strftime('%Y-%m-%d'),
            datetime.fromtimestamp(cursor, tz=UTC).strftime('%Y-%m-%d'),
            len(items),
            len(rows) - before,
        )
        if backfill:
            empty_streak = 0 if items else empty_streak + 1
            if empty_streak >= _EMPTY_STREAK_LIMIT:
                break
        cursor = chunk_start

    if backfill:
        cursors[account_id] = 'done'
        _save_cursors(cursors)


def main() -> None:
    parser = argparse.ArgumentParser(
        description='Sync Monobank statements to Google Drive.'
    )
    parser.add_argument(
        '--backfill',
        action='store_true',
        help='Walk backwards per account until 12 empty months or 2017-11-01.',
    )
    args = parser.parse_args()

    logging.basicConfig(
        level=logging.INFO,
        format='%(asctime)s %(levelname)s %(message)s',
        datefmt='%Y-%m-%d %H:%M:%S',
    )

    client = _Client(_load_token())
    info = client.get('/personal/client-info')
    if not isinstance(info, dict) or not isinstance(info.get('accounts'), list):
        raise TypeError('Unexpected /personal/client-info payload')

    rows = _load_csv()
    cursors = _load_cursors() if args.backfill else {}
    now = int(time.time())

    for acc in info['accounts']:
        account_id = str(acc['id'])
        account = str(acc.get('type', account_id[:6]))
        code = int(acc['currencyCode'])
        currency = _CURRENCIES.get(code, str(code))
        _sync_account(
            client,
            account_id,
            account,
            currency,
            code,
            rows,
            cursors,
            backfill=args.backfill,
            now=now,
        )

    if args.backfill and _CURSOR_PATH.exists():
        _CURSOR_PATH.unlink()

    if rows:
        rclone = shutil.which('rclone')
        if rclone is None:
            raise FileNotFoundError('rclone not found in PATH')
        subprocess.run(
            [rclone, 'copyto', str(_CSV_PATH), 'gdrive:monobank.csv'],
            check=True,
        )
        _log.info('Uploaded gdrive:monobank.csv (%d rows)', len(rows))


if __name__ == '__main__':
    main()
