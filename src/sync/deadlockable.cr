# Use `-Ddeadlock_detection=<level>` to select a general protection level.
#
# - `basic` enables basic reentrancy checks only.
# - `default` or omitting the flag enables non-transitive detection.
# - `cycles` also detects longer cycles through checked exclusive locks.
# - `force` considers unchecked as checked, and is otherwise identical to `default`.
{% if (level = flag?(:deadlock_detection)) != false && !["basic", "default", "cycles", "force"].includes?(level) %}
  {% raise "Invalid deadlock_detection level: #{level}. Expected basic, default, cycles, or force." %}
{% end %}

# Deadlock algorithm as per DEADLOCKS AS RUNTIME EXCEPTIONS By Rafael Brandão
# Lôbo: https://scispace.com/pdf/deadlocks-as-runtime-exceptions-55xszs6s43.pdf
#
# Roughly:
#
# Whenever a lock is acquired, the lock object is added to the fiber local array
# `Fiber#owned_locks`, and consequently when a lock is released, the lock object
# is removed from that array.
#
# After failing to acquire a lock, the lock will iterate the list of acquired
# locks, and see if the current owner is waiting on any other held lock. If so,
# then we have identified a deadlock: the other fiber (waiting on the lock we
# own) is added to a "tainted" list of fibers on that lock, then the current
# fiber raises a deadlock exception.
#
# After acquiring a lock, the lock verifies whether the current fiber is in the
# lock's tainted list of fibers. If so, then we got a notified deadlock. The
# current fiber unlocks and raises a deadlock exception.

require "weak_ref"

class Fiber
  {% unless flag?(:deadlock_detection) == "basic" %}
    # :nodoc:
    #
    # Locks that the current fiber currently holds. The Array is only allocated
    # after acquiring a second lock while already holding a lock. A nil or empty
    # array thus means unlocked.
    property? owned_locks : Nil | Sync::Deadlockable | Array(Sync::Deadlockable)
  {% end %}

  {% if flag?(:deadlock_detection) == "cycles" %}
    # Actually a Sync::Deadlockable but that's a nilable module union and that's
    # not a valid atomic type, despite the final type being a nilable reference
    # union.
    @waiting_on_lock = Atomic(Pointer(Void)).new(Pointer(Void).null)

    # :nodoc:
    def waiting_on_lock=(waiting_on_lock : Sync::Deadlockable?)
      pointer = waiting_on_lock ? waiting_on_lock.as(Void*) : Pointer(Void).null
      @waiting_on_lock.set(pointer)
    end

    # :nodoc:
    def waiting_on_lock? : Sync::Deadlockable?
      # A non-null slot contains a reference published by a Sync::Deadlockable
      # lock. Cast the non-nil module type because the nilable module union
      # has a tagged representation.
      pointer = @waiting_on_lock.get
      pointer.unsafe_as(Sync::Deadlockable) unless pointer.null?
    end
  {% end %}
end

module Sync
  # :nodoc:
  module Deadlockable
    macro included
      {% raise "Sync::Deadlockable must be a Reference type" unless @type < Reference %}
    end

    # While most usages could merely check `Fiber#owned_locks`, to be able to
    # check for deadlocks across multiple locks, we need to know the current
    # owner of the lock.
    @locked_by = Atomic(Fiber?).new(nil)

    private def owns_lock? : Bool
      locked_by? == Fiber.current
    end

    protected def locked_by? : Fiber?
      {% if flag?(:deadlock_detection) == "basic" %}
        @locked_by.lazy_get
      {% else %}
        @locked_by.get(:relaxed)
      {% end %}
    end

    private def locked_by=(fiber : Fiber?)
      {% if flag?(:deadlock_detection) == "basic" %}
        @locked_by.lazy_set(fiber)
      {% else %}
        @locked_by.set(fiber, :relaxed)
      {% end %}
    end

    private def set_owner(counter = 1, &) : Nil
      fiber = Fiber.current

      self.locked_by = fiber
      @counter = counter if @type.reentrant?

      {% unless flag?(:deadlock_detection) == "basic" %}
        acquired_lock(fiber)
        detect_indirect_deadlock!(fiber) { yield }
      {% end %}
    end

    private def unset_owner : Nil
      self.locked_by = nil

      {% unless flag?(:deadlock_detection) == "basic" %}
        released_lock(Fiber.current)
      {% end %}
    end

    private def acquire_lock_slow : Nil
      {% if flag?(:deadlock_detection) == "basic" %}
        @mu.lock_slow { }
      {% elsif flag?(:deadlock_detection) == "cycles" %}
        fiber = Fiber.current
        begin
          @mu.lock_slow do
            detect_deadlock!

            # MU has queued this fiber. Publish before walking so that the
            # last fiber to publish in a cycle can see the other waiters.
            fiber.waiting_on_lock = self
            detect_cycle!(fiber)
          end
        ensure
          fiber.waiting_on_lock = nil
        end
      {% else %}
        @mu.lock_slow { detect_deadlock! }
      {% end %}
    end

    {% if flag?(:deadlock_detection) == "cycles" %}
      private def detect_cycle!(fiber : Fiber) : Nil
        # With both walkers starting at the current fiber, their first meeting
        # is at that fiber if it is part of the cycle.
        slow = fast = fiber
        cycle_size = 0
        loop do
          return unless slow = waiting_for_owner?(slow)
          return unless fast = waiting_for_owner?(fast)
          return unless fast = waiting_for_owner?(fast)
          cycle_size += 1
          break if slow == fast
        end
        return unless slow == fiber && cycle_size > 1

        # Walk the candidate cycle again to collect the diagnostic. The length
        # bounds this walk if ownership changes. A fiber that wakes and requeues
        # on the same lock can still appear as the same waiter.
        waits = [] of {Fiber, Deadlockable}
        waiter = fiber
        cycle_size.times do |index|
          return if index > 0 && waiter == fiber
          return unless lock = waiter.waiting_on_lock?
          return unless lock.waiting?(waiter)
          waits << {waiter, lock}
          return unless waiter = lock.locked_by?
        end
        return unless waiter == fiber

        raise Error::Deadlock.for_cycle(waits)
      end

      private def waiting_for_owner?(fiber : Fiber) : Fiber?
        if (lock = fiber.waiting_on_lock?) && lock.waiting?(fiber)
          lock.locked_by?
        end
      end
    {% end %}

    {% unless flag?(:deadlock_detection) == "basic" %}
      private struct Tainted
        @fiber : WeakRef(Fiber)
        @other_fiber : WeakRef(Fiber)
        getter other_lock : Deadlockable

        def initialize(fiber, other_fiber, @other_lock)
          @fiber = WeakRef.new(fiber)
          @other_fiber = WeakRef.new(other_fiber)
        end

        def fiber?
          @fiber.value
        end

        def other_fiber?
          @other_fiber.value
        end

        def lost_reference?
          fiber?.nil? || other_fiber?.nil?
        end
      end

      @mu : Sync::MU
      @tainted : Array(Tainted)?

      # Detects a deadlock involving multiple locks. For example 2 fibers
      # locking 2 mutexes in different order, each holding a lock that the other
      # is waiting on.
      private def detect_deadlock! : Nil
        # no owner? at worst the owner just unlocked and thus can't be waiting
        # on any lock owned by the current fiber (no deadlock)
        return unless owner = locked_by?

        fiber = Fiber.current
        Deadlockable.each_lock_owned_by(fiber) do |owned_lock|
          # is the lock's owner waiting on any lock we own?
          if owned_lock.waiting?(owner)
            # deadlock! taint the other fiber, so both sides will raise an
            # exception
            owned_lock.tainted(owner, fiber, self)
            raise Error::Deadlock.new(fiber, owner, owned_lock, self)
          elsif owner != locked_by?
            # the owner changed: abort (no deadlock)
            return
          end
        end
      end

      # Detects a deadlock involving multiple locks as reported by the fiber on
      # the other side of the deadlock that noticed the deadlock.
      private def detect_indirect_deadlock!(fiber : Fiber, &) : Nil
        if result = tainted?(fiber)
          # the current fiber has been involved in a deadlock that has been
          # detected and avoided, unlock and raise an exception so both sides of
          # the deadlock fail with a backtrace
          _, other_fiber, other_lock = result
          yield
          raise Error::Deadlock.new(fiber, other_fiber, other_lock, self)
        end
      end

      protected def tainted(fiber, other_fiber, other_lock) : Nil
        tainted = @tainted ||= [] of Tainted

        # there might be multiple deadlocks detected until fiber gets awoken, only
        # record the first notification
        unless tainted.any? { |entry| entry.fiber? == fiber }
          tainted << Tainted.new(fiber, other_fiber, other_lock)
        end
      end

      private def tainted?(fiber) : {Fiber, Fiber, Deadlockable}?
        return unless tainted = @tainted

        # both sides may have detected a deadlock in parallel and notified the
        # other side that won't lock then check for taintness; we eventually
        # cleanup collected lost references
        tainted.reject!(&.lost_reference?)

        # search for a deadlock notification
        if index = tainted.index { |entry| entry.fiber? == fiber }
          entry = tainted.delete_at(index)

          if other_fiber = entry.other_fiber?
            {fiber, other_fiber, entry.other_lock}
          end
        end
      end

      protected def waiting?(fiber)
        @mu.waiting?(fiber)
      end

      # :nodoc:
      private def acquired_lock(fiber : Fiber) : Nil
        case lock_or_locks = fiber.owned_locks?
        when Nil
          fiber.owned_locks = self
        when Sync::Deadlockable
          fiber.owned_locks = [lock_or_locks, self]
        when Array
          lock_or_locks << self
        end
      end

      private def released_lock(fiber : Fiber) : Nil
        if (locks = fiber.owned_locks?).is_a?(Array)
          locks.delete(self)
        else
          fiber.owned_locks = nil
        end
      end

      protected def owns_lock?(fiber : Fiber) : Bool
        case lock_or_locks = fiber.owned_locks?
        when Sync::Deadlockable
          lock_or_locks == self
        when Array
          lock_or_locks.includes?(self)
        else
          false
        end
      end

      protected def self.each_lock_owned_by(fiber : Fiber, &) : Nil
        case lock_or_locks = fiber.owned_locks?
        when Sync::Deadlockable
          yield lock_or_locks
        when Array
          lock_or_locks.each { |lock| yield lock }
        end
      end
    {% end %}
  end
end
