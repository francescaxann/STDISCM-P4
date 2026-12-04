import os
import threading
import time
from contextlib import contextmanager
from psycopg2.pool import ThreadedConnectionPool
from psycopg2 import OperationalError, InterfaceError


def pool(host, db="enrollment", user="postgres", password="postgres", minconn=2, maxconn=10, retries=30):
    last_error = None
    for attempt in range(retries):
        try:
            kwargs = dict(dbname=db, user=user, password=password, connect_timeout=2)
            if host in (os.getenv("DB_PRIMARY", "db-primary"), "db-primary"):
                replica = os.getenv("DB_REPLICA", "db-replica")
                kwargs["dsn"] = primary_read_dsn(host, replica)
            else:
                kwargs.update(host=host, port=5432)
            return ThreadedConnectionPool(minconn, maxconn, **kwargs)
        except Exception as exc:
            last_error = exc
            if attempt + 1 < retries:
                time.sleep(2)
    raise last_error or RuntimeError("Could not initialize database pool")


class LazyReplicaPool:
    """Replica pool that never makes a request wait on a dead replica.

    When the replica container is down, even resolving its hostname can take
    ~4 s inside Docker, longer than the view's 2 s gRPC deadline. So:
    - setting ``.pool = None`` (done by callers after a replica error) drops
      the pool and starts a cooldown, so reads go straight to the primary;
    - reconnecting happens in a background thread, never inside a request;
    - the pool is marked ``fail_fast`` so a dead connection raises at once
      instead of trying to open new ones.
    """

    def __init__(self, host, cooldown=5.0, **kwargs):
        self.host = host
        self.cooldown = cooldown
        self.kwargs = kwargs
        self._pool = None
        self.next_attempt = 0
        self._connecting = False
        self._lock = threading.Lock()

    @property
    def pool(self):
        return self._pool

    @pool.setter
    def pool(self, value):
        old, self._pool = self._pool, value
        if value is None:
            self.next_attempt = time.monotonic() + self.cooldown
            if old is not None:
                try:
                    old.closeall()
                except Exception:
                    pass

    def get(self):
        if self._pool is not None:
            return self._pool
        with self._lock:
            if self._connecting or time.monotonic() < self.next_attempt:
                return None
            self._connecting = True
            self.next_attempt = time.monotonic() + self.cooldown
        threading.Thread(target=self._connect, daemon=True).start()
        return None  # use the primary until the background connect succeeds

    def _connect(self):
        try:
            new_pool = pool(self.host, retries=1, **self.kwargs)
            new_pool.fail_fast = True
            self._pool = new_pool
        except Exception:
            pass
        finally:
            self._connecting = False


def _healthy_conn(pool_obj, attempts=3):
    """Borrow a connection, discarding pooled ones that died (e.g. after a DB restart or failover)."""
    fail_fast = getattr(pool_obj, "fail_fast", False)
    for _ in range(attempts):
        conn = pool_obj.getconn()
        try:
            with conn.cursor() as cur:
                cur.execute("SELECT 1")
            conn.rollback()
            return conn
        except (OperationalError, InterfaceError):
            try:
                pool_obj.putconn(conn, close=True)
            except Exception:
                pass
            if fail_fast:
                raise  # replica: let the caller fall back to the primary right away
    return pool_obj.getconn()


@contextmanager
def connection(pool_obj):
    conn = _healthy_conn(pool_obj)
    try:
        yield conn
    except OperationalError:
        try:
            conn.rollback()
        except Exception:
            pass
        try:
            pool_obj.putconn(conn, close=True)
        except Exception:
            try:
                conn.close()
            except Exception:
                pass
        raise
    except Exception:
        try:
            conn.rollback()
        except Exception:
            pass
        raise
    finally:
        try:
            if not getattr(conn, "closed", False):
                pool_obj.putconn(conn)
        except Exception:
            try:
                conn.close()
            except Exception:
                pass


def primary_read_dsn(primary_host="db-primary", replica_host="db-replica"):
    return (
        f"host='{primary_host},{replica_host}' port=5432 dbname=enrollment "
        "user=postgres password=postgres target_session_attrs=read-write connect_timeout=2"
    )
