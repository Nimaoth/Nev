{.push gcsafe.}
{.push raises: [].}

## Registry of in-flight background jobs which read from an editor (parallel text chunk generation).
## Everything that mutates or destroys an editor must join its jobs first. Main thread only.

type
  TextChunkJob* = ref object
    owner*: pointer
    join*: proc() {.gcsafe, raises: [].}

var gTextChunkJobs: seq[TextChunkJob]

proc registerTextChunkJob*(owner: pointer, join: proc() {.gcsafe, raises: [].}): TextChunkJob =
  result = TextChunkJob(owner: owner, join: join)
  {.cast(gcsafe).}:
    gTextChunkJobs.add result

proc unregisterTextChunkJob*(job: TextChunkJob) =
  {.cast(gcsafe).}:
    let index = gTextChunkJobs.find(job)
    if index >= 0:
      gTextChunkJobs.del(index)

proc joinTextChunkJobs*(owner: pointer) =
  ## Waits for all jobs reading from `owner`. Joined jobs stay registered until their owner
  ## drops them, joining is idempotent.
  {.cast(gcsafe).}:
    for job in gTextChunkJobs:
      if job.owner == owner:
        job.join()

var gBusyPools: seq[pointer]

proc claimTextChunkPool*(key: pointer): bool =
  ## Exclusive use of a shared resource (e.g. a syntax map's highlight cache pool) by one batch at a time.
  {.cast(gcsafe).}:
    if key in gBusyPools:
      return false
    gBusyPools.add key
    return true

proc releaseTextChunkPool*(key: pointer) =
  {.cast(gcsafe).}:
    let index = gBusyPools.find(key)
    if index >= 0:
      gBusyPools.del(index)
