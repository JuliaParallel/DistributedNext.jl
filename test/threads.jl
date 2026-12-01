using Test
using DistributedNext
using Base.Iterators: product

exeflags = ("--startup-file=no",
            "--check-bounds=yes",
            "--depwarn=error",
            "--threads=2")

function call_on(f, wid, tid)
    remotecall(wid) do
        t = Task(f)
        ccall(:jl_set_task_tid, Cvoid, (Any, Cint), t, tid - 1)
        schedule(t)
        @assert Threads.threadid(t) == tid
        t
    end
end

mutable struct RemoteRefFinalizerTrigger end

@noinline function arm_remote_ref_finalizer(r, called)
    trigger = RemoteRefFinalizerTrigger()
    finalizer(trigger) do _
        called[] = true
        # Exercise the library finalizer in a real GC context, without relying
        # on the optimizer dropping its last root for `r` at a particular line.
        DistributedNext.finalize_ref(r)
    end
    nothing
end

function capture_remote_ref_finalizers()
    mktemp() do _, io
        redirect_stderr(io) do
            for _ in 1:4
                GC.gc(true)
            end
        end
        flush(io)
        seekstart(io)
        read(io, String)
    end
end

@testset "Remote reference finalizers defer process-registry locking" begin
    procs_added = addprocs(1; exeflags)
    pid = only(procs_added)
    try
        capture_remote_ref_finalizers() # compile before holding a registry
        for registry in (:map_del_wrkr, :map_pid_wrkr), kind in (:channel, :future)
            r = kind === :channel ? RemoteChannel(pid) : remotecall(identity, pid, nothing)
            kind === :channel && put!(r, nothing) # allocate its lazy backing store
            wait(r) # wait without caching a Future's value in this process
            rid = remoteref_id(r)
            @test remotecall_fetch(pid, rid) do id
                lock(DistributedNext.CTX[].client_refs.lock) do
                    haskey(DistributedNext.CTX[].pgrp.refs, id)
                end
            end
            kind === :future && @test (@atomic r.v) === nothing
            held = Channel{Nothing}(1)
            release = Base.Event()
            locked = Threads.Atomic{Bool}(false)
            registry_lock = getproperty(DistributedNext.CTX[], registry).lock
            owner = Threads.@spawn lock(registry_lock) do
                locked[] = true
                put!(held, nothing)
                try
                    wait(release)
                finally
                    locked[] = false
                end
            end
            @test timedwait(() -> isready(held) || istaskdone(owner), 30) === :ok
            istaskdone(owner) && fetch(owner)
            @test isready(held)
            called = Ref(false)
            # A failed regression remains bounded even if finalization waits.
            rescue = Timer(_ -> notify(release), 30)
            captured = ""
            held_during_gc = finalized = false
            try
                arm_remote_ref_finalizer(r, called)
                captured = capture_remote_ref_finalizers()
                held_during_gc = locked[]
                finalized = r.where == 0
            finally
                notify(release)
                fetch(owner)
                close(rescue)
                finalize(r)
            end
            @test called[]
            @test held_during_gc
            @test finalized
            @test !occursin("error in running finalizer", captured)
            @test timedwait(30) do
                remotecall_fetch(pid, rid) do id
                    lock(DistributedNext.CTX[].client_refs.lock) do
                        !haskey(DistributedNext.CTX[].pgrp.refs, id)
                    end
                end
            end === :ok
        end
    finally
        rmprocs(procs_added)
    end
end

# Run function on process holding the data to only serialize the result of f.
# This becomes useful for things that cannot be serialized (e.g. running tasks)
# or that would be unnecessarily big if serialized.
fetch_from_owner(f, rr) = remotecall_fetch(f ∘ fetch, rr.where, rr)

isdone(rr) = fetch_from_owner(istaskdone, rr)
isfailed(rr) = fetch_from_owner(istaskfailed, rr)

@testset "RemoteChannel allows put!/take! from thread other than 1" begin
    ws = ts = product(1:2, 1:2)

    # We want (the default) laziness, so that we wait for `Worker.c_state`!
    procs_added = addprocs(2; exeflags, lazy=true)

    @testset "from worker $w1 to $w2 via 1" for (w1, w2) in ws
        @testset "from thread $w1.$t1 to $w2.$t2" for (t1, t2) in ts
            p1 = procs_added[w1]
            p2 = procs_added[w2]
            chan_id = first(procs_added)
            chan = RemoteChannel(chan_id)
            send = call_on(p1, t1) do
                put!(chan, nothing)
            end
            recv = call_on(p2, t2) do
                take!(chan)
            end

            # Wait on the spawned tasks on the owner. Note that we use
            # timedwait() instead of @sync to avoid deadlocks.
            t1 = Threads.@spawn fetch_from_owner(wait, recv)
            t2 = Threads.@spawn fetch_from_owner(wait, send)
            @test timedwait(() -> istaskdone(t1), 60) == :ok
            @test timedwait(() -> istaskdone(t2), 60) == :ok

            # Check the tasks
            @test isdone(send)
            @test isdone(recv)

            @test !isfailed(send)
            @test !isfailed(recv)
        end
    end

    rmprocs(procs_added)
end
