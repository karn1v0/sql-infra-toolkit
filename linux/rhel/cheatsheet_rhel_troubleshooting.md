# Cheatsheet: Diagnòstic en Calent a RHEL (Servidors de Bases de Dades)

Referència ràpida d'ordres de només lectura per diagnosticar incidències de xarxa, CPU, memòria, E/S i serveis en entorns crítics 24x7.

---

## 1. Xarxa (`ss`, `tcpdump`, `nmcli`)

| Objectiu | Comanda |
| :--- | :--- |
| Sockets TCP en escolta amb procés | `ss -tulpn` |
| Resum d'estats de connexions (detecció de `TIME_WAIT` / `CLOSE_WAIT`) | `ss -s` |
| Connexions actives al port SQL (`1433` o `<PORT_SQL>`) | `ss -tnp state established '( dport = :1433 or sport = :1433 )'` |
| Captura ràpida de paquets sense resolució DNS | `tcpdump -nn -i <INTERFICIE> host <IP_DESTI> and port <PORT_SQL> -c 100` |
| Captura de retransmissions o resets TCP (`RST`/`SYN`) | `tcpdump -nn -i <INTERFICIE> 'tcp[tcpflags] & (tcp-rst|tcp-syn) != 0 and port <PORT_SQL>'` |
| Estat de dispositius i connexions de xarxa | `nmcli device status && nmcli connection show --active` |
| Detall d'IP, MTU, rutes i DNS d'una interfície | `nmcli device show <INTERFICIE>` |

---

## 2. CPU, E/S i Memòria (`pidstat`, `vmstat`, `iostat`, `sar`)

| Objectiu | Comanda |
| :--- | :--- |
| Resum global de CPU, memòria, swap i `iowait` cada 1s (10 mostres) | `vmstat -w -t 1 10` |
| Latència i cua de disc per dispositiu (`await`, `%util`, `aqu-sz`) | `iostat -xz -t 1 10` |
| Consum de CPU per procés/fil en temps real | `pidstat -u -p ALL 1 5` |
| Consum d'E/S de disc per procés | `pidstat -d 1 5` |
| Canvis de context voluntaris/involuntaris per procés | `pidstat -w 1 5` |
| Històric de CPU del dia actual (`sysstat`) | `sar -u` |
| Històric de càrrega i cua d'execució del dia | `sar -q` |
| Històric de memòria i paginació/swap | `sar -r && sar -W` |
| Històric d'E/S per dispositiu | `sar -d -p` |

### Senyals d'alerta ràpids
- **`vmstat`:** `si`/`so` > 0 sostingut indica *swapping* actiu; `b` elevat indica processos bloquejats esperant E/S.
- **`iostat -xz`:** `await` > 10–15 ms en volums de log de transaccions o `%util` > 85% sostingut indica coll d'ampolla d'emmagatzematge.

---

## 3. Serveis i Logs (`systemctl`, `journalctl`)

| Objectiu | Comanda |
| :--- | :--- |
| Serveis fallats a tot el sistema | `systemctl --failed` |
| Estat detallat d'un servei (ex. `mssql-server`, `tuned`) | `systemctl status <SERVEI> --no-pager -l` |
| Errors i crítics del sistema des de l'última arrencada | `journalctl -b -p err..emerg --no-pager` |
| Logs en directe d'un servei específic | `journalctl -u <SERVEI> -f` |
| Logs d'un servei en les últimes 2 hores | `journalctl -u <SERVEI> --since "2 hours ago" --no-pager` |
| Detecció d'events OOM Killer del kernel | `journalctl -k --grep="Out of memory|Killed process" --no-pager` |
| Revisar límits reals aplicats a un procés en execució | `cat /proc/<PID>/limits` |
