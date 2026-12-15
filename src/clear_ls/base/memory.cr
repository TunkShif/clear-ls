module ClearLS
  # Returns free libc heap memory to the OS and reports process memory
  # across OS, Boehm GC, and libc malloc layers.
  #
  # Tree-sitter allocates with libc malloc (`-Dcrystal_tree_sitter_no_init`).
  # Parsing on parallel workers leaves each thread's malloc arena full of
  # freed blocks after the trees are dropped: on Marten 130 of 234 MB RSS
  # right after indexing; `malloc_trim` gives it back in ~20 ms. Call it
  # after a batch of native allocations is released (indexing, a large
  # search). No-op where glibc's `malloc_trim` doesn't exist.
  module Memory
    {% if flag?(:linux) && flag?(:gnu) %}
      lib LibMalloc
        struct MallInfo2
          arena : LibC::SizeT
          ordblks : LibC::SizeT
          smblks : LibC::SizeT
          hblks : LibC::SizeT
          hblkhd : LibC::SizeT
          usmblks : LibC::SizeT
          fsmblks : LibC::SizeT
          uordblks : LibC::SizeT
          fordblks : LibC::SizeT
          keepcost : LibC::SizeT
        end

        fun malloc_trim(pad : LibC::SizeT) : LibC::Int
        fun mallinfo2 : MallInfo2
      end

      def self.trim : Nil
        LibMalloc.malloc_trim(0)
      end

      def self.libc_stats
        m = LibMalloc.mallinfo2
        {
          allocator: "glibc",
          arena:     m.arena.to_i64,
          uordblks:  m.uordblks.to_i64,
          fordblks:  m.fordblks.to_i64,
          hblkhd:    m.hblkhd.to_i64,
          keepcost:  m.keepcost.to_i64,
        }
      end
    {% elsif flag?(:darwin) %}
      lib LibMalloc
        struct MallocStatistics
          blocks_in_use : UInt32
          size_in_use : LibC::SizeT
          max_size_in_use : LibC::SizeT
          size_allocated : LibC::SizeT
        end

        fun malloc_zone_statistics(zone : Void*, stats : MallocStatistics*) : Void
      end

      def self.trim : Nil
      end

      def self.libc_stats
        LibMalloc.malloc_zone_statistics(Pointer(Void).null, out s)
        {
          allocator:       "darwin",
          blocks_in_use:   s.blocks_in_use.to_i64,
          size_in_use:     s.size_in_use.to_i64,
          max_size_in_use: s.max_size_in_use.to_i64,
          size_allocated:  s.size_allocated.to_i64,
        }
      end
    {% else %}
      def self.trim : Nil
      end

      def self.libc_stats
        {allocator: "unknown"}
      end
    {% end %}

    {% if flag?(:linux) %}
      def self.os_stats
        rollup = parse_proc_kb("/proc/self/smaps_rollup")
        status = parse_proc_kb("/proc/self/status")
        {
          platform:            "linux",
          rss_bytes:           rollup["Rss"]? || status["VmRSS"]? || 0_i64,
          rss_anon_bytes:      rollup["RssAnon"]? || status["RssAnon"]? || 0_i64,
          pss_bytes:           rollup["Pss"]? || 0_i64,
          private_dirty_bytes: rollup["Private_Dirty"]? || 0_i64,
          vm_rss_bytes:        status["VmRSS"]? || 0_i64,
          vm_hwm_bytes:        status["VmHWM"]? || 0_i64,
          vm_size_bytes:       status["VmSize"]? || 0_i64,
        }
      end

      private def self.parse_proc_kb(path : String) : Hash(String, Int64)
        result = {} of String => Int64
        begin
          File.each_line(path) do |line|
            if colon = line.index(':')
              key = line[0, colon]
              rest = line[colon + 1..].lstrip
              if sp = rest.index(' ')
                if kb = rest[0, sp].to_i64?
                  result[key] = kb * 1024_i64
                end
              end
            end
          end
        rescue File::Error | IO::Error
        end
        result
      end
    {% elsif flag?(:darwin) %}
      lib LibMach
        TASK_VM_INFO = 22

        struct TaskVmInfoRev1
          virtual_size : UInt64
          region_count : Int32
          page_size : Int32
          resident_size : UInt64
          resident_size_peak : UInt64
          device : UInt64
          device_peak : UInt64
          internal : UInt64
          internal_peak : UInt64
          external : UInt64
          external_peak : UInt64
          reusable : UInt64
          reusable_peak : UInt64
          purgeable_volatile_pmap : UInt64
          purgeable_volatile_resident : UInt64
          purgeable_volatile_virtual : UInt64
          compressed : UInt64
          compressed_peak : UInt64
          compressed_lifetime : UInt64
          phys_footprint : UInt64
        end

        fun mach_task_self : UInt32
        fun task_info(target_task : UInt32, flavor : Int32, info : Void*, count : UInt32*) : Int32
      end

      def self.os_stats
        info = uninitialized LibMach::TaskVmInfoRev1
        count = (sizeof(LibMach::TaskVmInfoRev1) // sizeof(UInt32)).to_u32
        ok = LibMach.task_info(LibMach.mach_task_self, LibMach::TASK_VM_INFO, pointerof(info).as(Void*), pointerof(count)) == 0
        {
          platform:             "darwin",
          phys_footprint_bytes: ok ? info.phys_footprint.to_i64 : 0_i64,
          resident_size_bytes:  ok ? info.resident_size.to_i64 : 0_i64,
          resident_peak_bytes:  ok ? info.resident_size_peak.to_i64 : 0_i64,
          virtual_size_bytes:   ok ? info.virtual_size.to_i64 : 0_i64,
        }
      end
    {% else %}
      def self.os_stats
        {platform: "unknown"}
      end
    {% end %}

    def self.gc_stats
      s = GC.prof_stats
      live = s.heap_size.to_i64 - s.free_bytes.to_i64 - s.unmapped_bytes.to_i64
      {
        heap_size:                 s.heap_size.to_i64,
        free_bytes:                s.free_bytes.to_i64,
        unmapped_bytes:            s.unmapped_bytes.to_i64,
        live_bytes:                live < 0 ? 0_i64 : live,
        bytes_since_gc:            s.bytes_since_gc.to_i64,
        obtained_from_os_bytes:    s.obtained_from_os_bytes.to_i64,
        gc_no:                     s.gc_no.to_i64,
        reclaimed_bytes_before_gc: s.reclaimed_bytes_before_gc.to_i64,
      }
    end
  end
end
