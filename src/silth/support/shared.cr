module Silth
  # :nodoc:
  #
  # State shared by every request, safe when `server.threads` runs fibers on
  # several threads. Reads take no lock; builds and writes take one.
  module Shared
    # Reentrant and common to all values: building one may need another (the
    # session store needs the encryptor, which needs the application key).
    LOCK = Mutex.new(:reentrant)

    # A value built on first use, once.
    #
    # ```
    # @@assets = Shared::Lazy(Assets).new { Assets.new }
    # @@assets.get
    # ```
    class Lazy(T)
      @value : T?
      @ready = Atomic(Bool).new(false)

      def initialize(&@build : -> T)
      end

      def get : T
        return @value.as(T) if @ready.get(:acquire)
        LOCK.synchronize do
          set(@build.call) unless @ready.get(:acquire)
          @value.as(T)
        end
      end

      def get? : T?
        @value if @ready.get(:acquire)
      end

      def set(value : T) : T
        LOCK.synchronize do
          @value = value
          @ready.set(true, :release)
        end
        value
      end

      # Forgets the value: the next `get` builds it again.
      def reset : Nil
        LOCK.synchronize { @ready.set(false, :release) }
      end
    end

    # Named values (caches, disks, encryptors…). Every write replaces the hash
    # by a copy, so a reader always sees a complete one.
    class Registry(V)
      @entries = Atomic(Hash(String, V)).new({} of String => V)

      def []?(key : String) : V?
        to_h[key]?
      end

      def []=(key : String, value : V) : V
        update { |entries| entries[key] = value }
        value
      end

      # The value of *key*, built once by the block when missing.
      def fetch(key : String, & : -> V) : V
        if found = self[key]?
          return found
        end
        LOCK.synchronize { self[key]? || (self[key] = yield) }
      end

      def delete(key : String) : Nil
        update(&.delete(key))
      end

      def clear : Nil
        update(&.clear)
      end

      # The current entries: read them, never change them.
      def to_h : Hash(String, V)
        @entries.get(:acquire)
      end

      # Changes a copy of the entries, then publishes it.
      def update(& : Hash(String, V) ->) : Nil
        LOCK.synchronize do
          copy = to_h.dup
          yield copy
          @entries.set(copy, :release)
        end
      end
    end

    # A list of callbacks, read far more often than it grows.
    class List(T)
      @items = Atomic(Array(T)).new([] of T)

      def <<(item : T) : self
        LOCK.synchronize { @items.set(to_a + [item], :release) }
        self
      end

      def each(& : T ->) : Nil
        to_a.each { |item| yield item }
      end

      def empty? : Bool
        to_a.empty?
      end

      def size : Int32
        to_a.size
      end

      def clear : Nil
        LOCK.synchronize { @items.set([] of T, :release) }
      end

      # The current items: read them, never change them.
      def to_a : Array(T)
        @items.get(:acquire)
      end
    end
  end
end
