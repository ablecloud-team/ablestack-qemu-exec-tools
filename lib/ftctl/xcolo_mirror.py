"""Mirror writable QEMU block backends while their guest is running."""

import os
import time

from xcolo_release import ReleaseError, wait_for


class LiveMirrors:
    def __init__(self, source):
        self.source = source
        self.running = set()

    def jobs(self):
        return {job["device"]: job for job in self.source.qmp("query-block-jobs")}

    def start(self, job_id, source_node, target_node):
        if job_id in self.jobs():
            raise ReleaseError(f"{job_id}: a mirror already exists")
        # The source stays authoritative during the copy. Keep its guest
        # writes independent of replica latency until the final flush.
        self.source.qmp(
            "blockdev-mirror", device=source_node, target=target_node, sync="full",
            **{"job-id": job_id, "copy-mode": "background", "on-source-error": "report",
               "on-target-error": "report", "auto-dismiss": False},
        )
        self.running.add(job_id)

    def ready(self, jobs=None):
        if jobs is None:
            jobs = self.jobs()
        for name in self.running:
            job = jobs.get(name)
            if job is None or job.get("io-status") != "ok" or job.get("paused"):
                raise ReleaseError(f"{name}: mirror failed or stopped")
        return all(jobs[name]["ready"] for name in self.running)

    def wait_ready(self, timeout):
        if os.environ.get("FTCTL_XCOLO_VERIFY_MODE") != "sample":
            return wait_for(self.ready, "online disk mirrors did not converge", timeout)
        # Fail a stalled member even when another disk continues to progress.
        progress = {name: (-1, time.monotonic()) for name in self.running}

        def converged():
            jobs = self.jobs()
            if self.ready(jobs):
                return True
            now = time.monotonic()
            for name, (highest, changed) in progress.items():
                job = jobs[name]
                offset = job.get("offset", 0)
                if job["ready"] or offset > highest:
                    progress[name] = max(highest, offset), now
                elif now - changed >= timeout:
                    raise ReleaseError(f"{name}: online disk mirror stalled")
            return False

        wait_for(converged, "online disk mirrors did not converge", 7200)

    def finish(self):
        # Non-forced cancellation after READY performs a final flush without
        # pivoting the guest onto the remote disk. No writer may run in the gap
        # between releasing the jobs and installing the replication children.
        if not self.running or not self.ready():
            raise ReleaseError("all disk mirrors must be ready at the cutover boundary")
        for name in sorted(self.running):
            self.source.qmp("block-job-cancel", device=name, force=False)
        results = self.concluded("online disk mirrors did not release", 8)
        if any(job.get("error") for job in results.values()):
            raise ReleaseError("online disk mirror reported an error at cutover")
        self.dismiss()

    def concluded(self, reason, timeout):
        def check():
            jobs = {job["id"]: job for job in self.source.qmp("query-jobs") if job["id"] in self.running}
            if self.running == jobs.keys() and all(job["status"] == "concluded" for job in jobs.values()):
                results.update(jobs)
                return True
            return False

        results = {}
        wait_for(check, reason, timeout, interval=0.05)
        return results

    def dismiss(self):
        for name in sorted(self.running):
            self.source.qmp("job-dismiss", id=name)
            self.running.remove(name)

    def abort(self):
        if not self.running:
            return
        for job in self.source.qmp("query-jobs"):
            if job["id"] in self.running and job["status"] != "concluded":
                self.source.qmp("block-job-cancel", device=job["id"], force=True)
        self.concluded("cannot cancel online disk mirrors", 12)
        self.dismiss()
