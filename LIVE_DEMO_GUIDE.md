# P4 Live Demo Guide (Windows)

How to run the Distributed Online Enrollment System by hand for the live demo. `demo.sh` (Option B at the bottom) does the same steps for you as a script.

---

## 0. Before the demo

- [ ] **Decide which version you're demoing**: fixed (this folder) or original (backup on the Desktop). See section 10.
- [ ] **Docker Desktop is open** and says **Engine running**. Every command fails without it. If it errors on start, see section 9.1. To avoid the usual `engine.sock` error, rename the `docker-secrets-engine` folder *before* opening Docker.
- [ ] Open a terminal in the project folder. All `docker compose` commands must run from here, where `docker-compose.yml` is:
  ```powershell
  cd "C:\Users\Vaughn Sy\Desktop\DLSU\DLSU_ACAD\STDISCM\P4"
  ```
- [ ] **Do one full rehearsal** beforehand. The first build downloads images and takes a few minutes, so get that over with early.
- [ ] Make the terminal font bigger. The audience will be watching it.
- [ ] Have two browser windows ready:
  - **Normal window**: student
  - **Incognito window**: faculty

### Accounts

| Role | Username | Password |
|---|---|---|
| Student | `student` | `1234` |
| Faculty | `faculty` | `1234` |

Student ID (for the faculty grade form): `11111111-1111-1111-1111-111111111111`

### Seed data (after a reset)

| Course ID | Code | Slots | Student enrolled? | Student's grade |
|---|---|---|---|---|
| 1 | CS101 | 3 | No | — |
| 2 | CS201 | 2 | No | — |
| 3 | NET301 | 1 | No | — |
| 4 | CS100 *(past term, closed)* | 0 | Yes | A |
| 5 | MATH101 *(past term, closed)* | 0 | Yes | B+ |

> Past courses have 0 slots, so they never appear on the Courses page. They exist so the student has **previous grades** for courses they actually took. Every grade in the database belongs to a real enrollment.

---

## 1. The nodes

| Node | Role | Internal IP | Port |
|---|---|---|---|
| `view-node` | Website (Flask MVC view) | 172.28.0.2 | **https://localhost:8443** |
| `auth-node` | Login/logout, issues JWTs | 172.28.0.20 | 50051 (gRPC) |
| `course-node` | Courses and enrollment | 172.28.0.21 | 50052 (gRPC) |
| `grade-node` | Grades and faculty upload | 172.28.0.22 | 50053 (gRPC) |
| `audit-node` | Audit log and receipts | 172.28.0.23 | 50054 (gRPC) |
| `db-primary` | PostgreSQL primary (all writes) | 172.28.0.10 | 5432 |
| `db-replica` | PostgreSQL replica (live read-only copy) | 172.28.0.11 | 5432 |

---

## 2. Start the system

```powershell
docker compose build base-node
```
```powershell
docker compose up --build -d
```
```powershell
docker compose ps
```

All 7 containers should show `running`, and both databases should show `(healthy)`.

Open **https://localhost:8443** and click **Advanced → Continue to localhost**. The certificate is self-signed, so the warning is expected.

> You only need `build base-node` the first time, or after changing `Dockerfile.base` or `requirements.txt`. After changing Python code, `docker compose up --build -d` is enough.

**Optional:** show that each node has its own IP:
```powershell
docker inspect -f "{{.Name}}  {{range .NetworkSettings.Networks}}{{.IPAddress}}{{end}}" $(docker compose ps -q)
```

---

## 3. Core features

### Test 1: Login / logout (JWT sessions)
1. Normal window: log in as `student` / `1234`. You land on the dashboard.
2. Click through **Courses**, **Grades** and **Receipts**. The same session works on every node.
3. Click **Logout**, then press **Back** and refresh. You're sent back to Sign in.

### Test 2: View available courses
1. Log in as the student and open **Courses**. CS101, CS201 and NET301 show with their open slots.

### Test 3: Enroll in a course
1. Click **Enroll** on CS101: "Enrolled successfully", and slots go 3 → 2.
2. Click **Enroll** on CS101 again: "Already enrolled".
3. Enroll in NET301 (the last slot). It disappears from the list because it's full.

Optional: show the slot counts in the database:
```powershell
docker compose exec db-primary psql -U postgres -d enrollment -c "SELECT code, slots_available FROM courses ORDER BY id;"
```

### Test 4: View previous grades
1. Student: open **Grades**. It shows the previous grades: CS100 A and MATH101 B+.
2. Point out that these are past-term courses the student was enrolled in. The open courses (CS101, CS201, NET301) have no grades yet.

### Test 5: Faculty uploads grades
1. Incognito window: log in as `faculty` / `1234` and open **Grades**.
2. Pick `student`, course `3`, grade `A`, and save: "Grade saved". This works because the student is enrolled in NET301 from Test 3.
3. Try course `2`: "Student is not enrolled in this course".
4. Student window: refresh **Grades**. NET301 A now appears.

### Test 6: Receipts (bonus feature on its own node)
1. Student: open **Receipts**. Receipts from your enrollments were created automatically.
2. Create a receipt (course `1`, any details), then **update** it, then **delete** it.

---

## 4. Fault tolerance: stop a node, show the effect, start it again

Pattern for every node:
```powershell
docker compose stop <node>
```
Show the effect in the browser, then:
```powershell
docker compose start <node>
```
Wait about 3 seconds and refresh. The feature is back.

| Node to stop | What you show while it's down |
|---|---|
| `auth-node` | Student window: Courses and Grades **still work**, because the existing session is verified locally with the JWT public key. Incognito: log out, then try to log in: "Authentication service unavailable". |
| `course-node` | Courses shows **"Unavailable"**. Grades and Receipts still work. |
| `grade-node` | Grades shows **"Unavailable"**. Courses and Enroll still work. |
| `audit-node` | Receipts shows **"Unavailable"**. Enrolling in a course still says "Enrolled successfully". |
| `db-replica` | **Nothing breaks.** Courses and Grades still load (instantly) because reads fall back to the primary. |
| `db-primary` | Courses and Grades **still load**, and login still works, because those reads come from the replica. ⏱️ **Each page takes about 5–6 seconds**, so wait for it before clicking again. Enroll shows "Course service unavailable", because writes need the primary. Receipts shows "Unavailable", because audit-node only uses the primary. |

**Talking points:**
- Each node is a separate container with its own IP. The nodes talk only over gRPC.
- Every gRPC call has a 2-second timeout, and reads get one retry. A dead node can't hang the site; it just shows "Unavailable" on its own page.
- Audit calls time out after 0.5 seconds and are skipped, so a dead audit-node never blocks enrollment.

---

## 5. Bonus: redundant database

**Show that the replica is a live copy:**
```powershell
docker compose exec db-replica psql -U postgres -d enrollment -c "SELECT pg_is_in_recovery();"
```
This returns `t`, meaning it's a replica (standby).

```powershell
docker compose exec db-replica psql -U postgres -d enrollment -c "SELECT c.code, g.grade FROM grades g JOIN courses c ON c.id = g.course_id ORDER BY c.id;"
```
This shows the same grades as the primary, including the one faculty just uploaded.

**Optional: check replication status on the primary:**
```powershell
docker compose exec db-primary psql -U postgres -d enrollment -c "SELECT application_name, state, sync_state FROM pg_stat_replication;"
```

### Failover (⚠️ always do this LAST)

1. Stop the primary:
   ```powershell
   docker compose stop db-primary
   ```
2. Promote the replica to be the new primary:
   ```powershell
   docker compose exec db-replica psql -U postgres -c "SELECT pg_promote();"
   ```
3. Show in the terminal that the replica is now the primary:
   ```powershell
   docker compose exec db-replica psql -U postgres -d enrollment -c "SELECT pg_is_in_recovery();"
   ```
   This now returns `f`: it's no longer a standby.
   ```powershell
   docker compose exec db-replica psql -U postgres -d enrollment -c "INSERT INTO audit_log(event_type, details) VALUES ('FAILOVER', 'write on promoted replica') RETURNING id, event_type;"
   ```
   The insert succeeds, so it accepts writes now. Before promotion, the same command fails with "read-only transaction".
4. **Do NOT start `db-primary` again.** That would give you two writable databases (split-brain). Reset instead (section 7).

> ⚠️ **Don't demo failover by uploading a grade in the app.** Right after promotion, app writes usually show "Grade service unavailable", even though the grade *is* saved on the new primary. Each new write connection first tries the dead `db-primary` by name, and that takes longer than the view's 2-second limit. The terminal proof above is reliable. If asked: promotion works and the data is written; reconnecting the app is the slow part.

---

## 6. Bonus: connection pooling

```powershell
docker compose exec db-primary psql -U postgres -d enrollment -c "SELECT client_addr, state, count(*) AS connections FROM pg_stat_activity WHERE datname='enrollment' AND client_addr IS NOT NULL GROUP BY 1,2 ORDER BY 1;"
```

1. Run it once. You'll see a small number of connections per node (`.20` auth, `.21` course, `.22` grade, `.23` audit).
2. Click around the site: refresh Courses, Grades and Receipts several times.
3. Run it again. The counts stay the same, because each node reuses a pool of 2–10 connections instead of opening one per request.

---

## 7. Reset / shut down

**Fresh data** (wipes the database back to the seed data). Use this between takes and always after a failover:
```powershell
docker compose down -v
```
```powershell
docker compose up -d
```
Wait until `docker compose ps` shows both databases `(healthy)`.

**Shut down** (data kept):
```powershell
docker compose down
```

**Free up memory afterwards** (stops Docker and the WSL virtual machine):
```powershell
docker desktop stop
```
```powershell
wsl --shutdown
```
Or right-click the whale icon in the system tray, choose **Quit Docker Desktop**, then run `wsl --shutdown`.

---

## 8. Quick reference: Docker Compose commands

| Command | What it does |
|---|---|
| `docker compose up -d` | Start all containers in the background |
| `docker compose up --build -d` | Rebuild images from the code, then start |
| `docker compose ps` | List containers and their status |
| `docker compose stop <node>` | Stop one node (simulates a crash) |
| `docker compose start <node>` | Start that node again |
| `docker compose logs -f <node>` | Show a node's live output (press Ctrl+C to exit) |
| `docker compose down` | Stop and remove all containers (data kept) |
| `docker compose down -v` | Same, plus wipe the database |

---

## 9. Troubleshooting

### 9.1 Docker Desktop won't start

**Error: `starting services: initializing Secrets Engine … engine.sock … The file cannot be accessed by the system`**

This is the one we keep hitting on this laptop. Docker leaves a file called `engine.sock` behind when it stops, and on the next launch it can't move that file out of the way. Fix:

1. Quit Docker Desktop completely: right-click the whale icon in the system tray, then **Quit Docker Desktop**. If it's stuck, open Task Manager and end every **Docker Desktop** and **com.docker.backend** process.
2. Rename the leftover folder. In PowerShell:
   ```powershell
   Rename-Item "$env:LOCALAPPDATA\docker-secrets-engine" ("docker-secrets-engine.old-" + (Get-Date -Format "yyyyMMdd-HHmmss"))
   ```
   Or in File Explorer: type `%LOCALAPPDATA%` in the address bar, then rename the `docker-secrets-engine` folder, e.g. add `.old`.
3. Reopen Docker Desktop and wait for **Engine running**.

> **Prevent it before the demo:** do step 2 *before* opening Docker Desktop, while Docker is fully closed. Docker then starts with a fresh folder. The old `.old*` folders can be deleted any time.

**Error: `failed to connect to the docker API at npipe:////./pipe/docker…`**

Docker Desktop isn't running, or its engine is still starting. Open Docker Desktop, wait until it says **Engine running**, then retry. Check from the terminal:
```powershell
docker info
```
If this prints server details, the engine is up.

**Docker Desktop says WSL is missing or needs an update**

Docker on Windows needs WSL 2. Open PowerShell **as Administrator**:
```powershell
wsl --install
```
```powershell
wsl --update
```
Reboot if asked, then reopen Docker Desktop. If an Ubuntu window asks you to create a Unix username, you can close it; Docker doesn't need it.

**Docker Desktop stuck on "Starting…" for more than 3 minutes**

1. Quit Docker Desktop (tray icon, then **Quit**, or Task Manager).
2. Run:
   ```powershell
   wsl --shutdown
   ```
3. Do the `docker-secrets-engine` rename above.
4. Reopen Docker Desktop.

**Start and stop Docker from the terminal**
```powershell
docker desktop start
```
```powershell
docker desktop stop
```

### 9.2 The app won't run

| Problem | Fix |
|---|---|
| Site doesn't load right after `up` | Wait 10–20 seconds for the databases to become healthy, then check `docker compose ps`. |
| First clicks are slow (several seconds) right after a reset | Normal warm-up on a brand-new database. Click through Courses, Grades and Receipts once before recording; after that, pages load in about 0.2 s. |
| A container keeps restarting or shows `Exited` | Run `docker compose logs <node>` to see why, then `docker compose up -d` to start it again. |
| A page is blank or erroring | Run `docker compose logs -f view-node` (or the relevant node) to see the error. |
| `no configuration file provided` | You're in the wrong folder. `cd` into the project folder (the one with `docker-compose.yml`). |
| Build fails while downloading (`pip`, `apt`, `pull`) | Check your internet connection and retry `docker compose up --build -d`. Do the first build at home before the demo, so the images are cached. |
| Login fails after changing DB settings | `docker compose down -v`, then `docker compose up -d`. |
| Old grades/courses still showing after changing `db/init.sql` | Seed data only loads on a fresh database: `docker compose down -v`, then `docker compose up -d`. |
| Port 8443 already in use, or `container name "/db-primary" is already in use` | The other copy (original or fixed) is still running. Run `docker compose down` in **that** folder first (see section 10). |
| Weird state after a failover | `docker compose down -v`, then `docker compose up -d`. |
| Browser says "Your connection is not private" | Expected (self-signed certificate). Click **Advanced → Continue to localhost**. |
| Laptop slow, `vmmemWSL` using lots of memory | Normal while Docker runs. After the demo, quit Docker Desktop, then run `wsl --shutdown`. |

### 9.3 Emergency reset (when everything is weird)

```powershell
docker compose down -v
```
```powershell
docker compose up --build -d
```
```powershell
docker compose ps
```
This takes about a minute and gives you a clean system with fresh seed data.

---

## 10. Switching between the fixed and original versions

| Version | Folder | Student's grades at start |
|---|---|---|
| **Fixed** (seed bug fixed) | `C:\Users\Vaughn Sy\Desktop\DLSU\DLSU_ACAD\STDISCM\P4` | CS100 A, MATH101 B+ (past courses, enrolled) |
| **Original** (partner's zip, untouched) | `C:\Users\Vaughn Sy\Desktop\STDISCM P4 original` | CS101 A, CS201 B+ (not enrolled; the known seed bug) |

Both use the same container names, IPs and port, so **only one can run at a time** on a laptop. Each folder keeps its own database, so switching never mixes their data.

**Switch from fixed to original:**
```powershell
cd "C:\Users\Vaughn Sy\Desktop\DLSU\DLSU_ACAD\STDISCM\P4"
```
```powershell
docker compose down
```
```powershell
cd "C:\Users\Vaughn Sy\Desktop\STDISCM P4 original"
```
```powershell
docker compose up --build -d
```

**Switch back:** the same steps, swapping the folders. The original folder has its own copy of this guide, matching its seed data.

> **What the fix is:** in the original `db/init.sql`, the student has grades in CS101/CS201 but no enrollment in them. The app itself can't create that (faculty can only grade enrolled students); only the seed data did. The fix moves the previous grades onto two closed past-term courses the student *was* enrolled in.
>
> **Second fix (replica down):** in the original, stopping `db-replica` made Grades (and sometimes Courses) show "Unavailable". The nodes kept retrying the dead replica, and that takes about 4 seconds, longer than the view's 2-second limit. Now a node skips the replica right after one failure and reconnects to it in the background (`common/db.py`, `grade-node/server.py`). `fault_test.sh` / `fault_test.ps1` now check that Grades and Courses both load with the replica down.

---

## 11. Running on the Mac (partner's laptop)

- `demo.sh` works natively in the Mac **Terminal**. No Git Bash needed.
- `./demo.sh cert` works on a Mac. It makes Chrome trust the certificate, so there's no warning. Quit and reopen Chrome after running it.
- If files were zipped or copied from Windows:
  - **`permission denied`** when running `./demo.sh`: run
    ```bash
    chmod +x demo.sh smoke_test.sh fault_test.sh compile_proto.sh
    ```
  - **`$'\r': command not found`** or **`bad interpreter`**: the file has Windows line endings. Run
    ```bash
    sed -i '' 's/\r$//' demo.sh smoke_test.sh fault_test.sh compile_proto.sh
    ```
- If she switches to the fixed version, run `docker compose down -v` once first, so the new seed data loads.
- The commands in this guide work in the Mac Terminal too. Only the `cd` paths differ.

---

## 12. Recommended live demo order

1. **Before:** `docker compose down -v`, then `docker compose up --build -d`. Check `docker compose ps` shows everything healthy, and have both browser windows logged out.
2. Show the nodes and IPs (section 2, optional command).
3. Tests 1 → 6 (section 3).
4. Fault tolerance, node by node (section 4). Do `db-primary` last, and start it again before moving on.
5. Replica proof (section 5), then connection pooling (section 6).
6. **Failover last of all** (section 5, Failover). Don't restart `db-primary` afterwards.
7. **After:** `docker compose down -v` if you'll demo again.

---

## 13. Likely questions (be ready)

| Question | Answer |
|---|---|
| How are sessions tracked across nodes? | auth-node signs a JWT (RS256) with its private key. Every other node checks the signature with the public key, so it doesn't need to ask auth-node. Logout adds the token's ID to a `revoked_tokens` table. |
| Why does the site still work when auth-node is down? | The view verifies the JWT locally with the public key when auth-node can't be reached. Only new logins need auth-node. |
| How do you stop a dead node from hanging the site? | Every gRPC call has a 2-second deadline (audit calls 0.5 seconds), and reads retry once. If a node still fails, its page shows "Unavailable" and the others carry on. |
| How do you prevent two students taking the last slot? | `SELECT … FOR UPDATE` locks the course row. The slot check, insert and decrement run in one transaction. |
| How does the redundant database work? | PostgreSQL streaming replication: the replica is a live read-only copy. Reads try the replica first and fall back to the primary. Writes go to the primary. Failover = promote the replica with `pg_promote()`. The nodes' multi-host connection string (`target_session_attrs=read-write`) then finds the new primary automatically. |
| Is failover automatic? | No, promotion is manual (one command). After that, the nodes' connection string (`host=db-primary,db-replica target_session_attrs=read-write`) finds the new primary, but the first writes can time out while they reconnect. Automatic failover would need a tool like Patroni or repmgr. |
| What's connection pooling here? | Each node keeps a `ThreadedConnectionPool` of 2–10 connections and checks each one before reuse, instead of opening a connection per request. |
| Why Docker and not VMs? | Docker was allowed. Each container is an isolated node with its own IP, and they talk only over the network (gRPC/TCP). |
| Known limitations? | Manual failover. Writes stop while the primary is down until promotion. The faculty form's student dropdown is hardcoded to the one seeded student. |

---

## Option B: use the script instead

`demo.sh` runs the same steps and pauses with `-> … [Enter]` at each point where you act in the browser. It must run in **Git Bash**, not PowerShell:

- **Open Git Bash here:** right-click the `P4` folder in File Explorer and choose **Open Git Bash here** (under *Show more options* on Windows 11).
- **From PowerShell:** `& "C:\Program Files\Git\bin\bash.exe" ./demo.sh <step>`

| Command | What it does |
|---|---|
| `./demo.sh prep` | Clean build, runs `smoke_test.sh` and `fault_test.sh`, then resets the data. Run once before the demo. |
| `./demo.sh reset` | Fresh database (between takes) |
| `./demo.sh status` | Containers and their IPs |
| `./demo.sh v1` | Login / logout |
| `./demo.sh v2` | View courses |
| `./demo.sh v3` | Enrollment |
| `./demo.sh v4` | View grades |
| `./demo.sh v5` | Faculty upload |
| `./demo.sh v6` | Stopping each node |
| `./demo.sh v7` | Replica and failover (answer **y** to promote only at the very end) |
| `./demo.sh v8` | Receipts |
| `./demo.sh v9` | Connection pooling |

> Skip `./demo.sh cert`. It only works on a Mac. Click through the browser warning instead.
