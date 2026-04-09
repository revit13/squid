# Squid Caching Overview: Main Features as a Download Service

This document describes Squid's main features as a download/caching service, focusing on eviction policies, ETag handling, storage architecture, and memory consumption.

## 1. Eviction Policies (Cache Replacement)

Squid implements pluggable replacement policies through the `RemovalPolicy` interface defined in `src/RemovalPolicy.h`. This allows administrators to choose the most appropriate eviction strategy for their workload.

### LRU (Least Recently Used)

**Implementation**: `src/repl/lru/store_repl_lru.cc`

The LRU policy maintains a doubly-linked list of cache entries:

- **Add Operation**: New entries are added to the tail of the list
- **Reference Operation**: When an entry is accessed, it's moved from its current position to the tail via `lru_referenced()`
- **Eviction**: Entries are removed from the head (oldest/least recently used)
- **Complexity**: O(1) for all operations
- **Purging**: `lru_purgeNext()` walks from the head, skipping locked entries and removing unlocked ones

**Key characteristics**:
- Simple and efficient
- Works well for workloads with temporal locality
- Low overhead

### Heap-based Policies

**Implementation**: `src/repl/heap/store_repl_heap.cc`

Squid supports three heap-based replacement policies:

#### LFUDA (Least Frequently Used with Dynamic Aging)
- Tracks access frequency with dynamic aging
- Prevents cache pollution from one-hit wonders
- Key function: `HeapKeyGen_StoreEntry_LFUDA()`

#### GDSF (Greedy-Dual Size Frequency)
- Considers both frequency and object size
- Optimizes hit rate and byte hit rate
- Key function: `HeapKeyGen_StoreEntry_GDSF()`

#### Heap-LRU
- Heap-based implementation of LRU
- Key function: `HeapKeyGen_StoreEntry_LRU()`

**Key characteristics**:
- O(log n) complexity for operations
- Dynamic aging factor: `h->theHeap->age += h->theHeap->age / 100000000`
- Better for complex workloads with varying object sizes and access patterns

### Configuration

Policies are configured in `squid.conf`:

```conf
# Disk cache replacement policy
cache_replacement_policy heap GDSF

# Memory cache replacement policy
memory_replacement_policy heap GDSF
```

Policy creation is handled by `createRemovalPolicy()` in `src/store.cc`.

---

## 2. ETag Handling

Squid implements HTTP ETag validation for efficient cache freshness checking, as defined in `src/ETag.cc`.

### ETag Structure

ETags can be either **strong** or **weak**:

- **Strong ETag**: `"etag-value"` - Indicates byte-for-byte equality
- **Weak ETag**: `W/"etag-value"` - Indicates semantic equality

### Parsing

The `etagParseInit()` function handles ETag parsing:

```c
int etagParseInit(ETag * etag, const char *str)
{
    etag->weak = !strncmp(str, "W/", 2);
    if (etag->weak)
        str += 2;
    // Validates quoted-string format
    if (len >= 2 && str[0] == '"' && str[len - 1] == '"')
        etag->str = str;
}
```

### Comparison Functions

- **Strong Equality** (`etagIsStrongEqual()`): Both ETags must be strong and strings must match exactly
- **Weak Equality** (`etagIsWeakEqual()`): Only string comparison, ignores weak flag

### Usage in Caching

1. **Storage**: ETags are stored with cached objects
2. **Validation**: Used in conditional requests (If-None-Match, If-Match headers)
3. **Efficiency**: Enables revalidation without re-downloading entire content

**Typical flow**:
```
Client → Squid: Request resource
Squid: Check cache + ETag
  If cache valid → Return cached content
  If cache stale:
    Squid → Origin: If-None-Match: ETag
    If ETag matches:
      Origin → Squid: 304 Not Modified
      Squid → Client: Return cached content (bandwidth saved!)
    If ETag changed:
      Origin → Squid: 200 + New content + New ETag
      Squid: Update cache
      Squid → Client: Return new content
```

---

## 3. Storage Architecture

### Memory Object Management

**Implementation**: `src/MemObject.cc`

The `MemObject` class represents in-memory cached objects:

- **URI Management**: `setUris()` stores both `storeId` (cache key) and `logUri` (for logging)
- **Policy Integration**: Each MemObject has a `RemovalPolicyNode` for eviction tracking
- **Reference Counting**: Tracks object usage to prevent premature eviction

### Store Client Interface

**Implementation**: `src/store_client.cc`

Key features:

#### Collapsed Forwarding

The `onCollapsingPath()` function enables multiple clients to share a single backend fetch:

```c
bool StoreClient::onCollapsingPath() const
{
    if (!Config.onoff.collapsed_forwarding)
        return false;
    // Check ACL configuration
    return checklist.fastCheck().allowed();
}
```

**Benefits**:
- Reduces origin server load
- Prevents duplicate requests for the same resource
- Improves cache efficiency during cache misses

### Store Digest

**Implementation**: `src/store_digest.cc`

A Bloom filter-based summary of cached content:

- **Purpose**: Quick lookup to determine if content might be cached
- **Capacity Calculation**: `storeDigestCalcCap()` bases capacity on store size and average object size
- **Optimization**: Targets 50% filter utilization for optimal performance (minimizes false positives)

```c
const uint64_t hi_cap = Store::Root().maxSize() / Config.Store.avgObjectSize;
const uint64_t lo_cap = 1 + Store::Root().currentSize() / Config.Store.avgObjectSize;
```

---

## 4. Memory Consumption

### Memory Pools

**Implementation**: `src/mem/Stats.cc`

Squid uses memory pools for efficient allocation:

- **Pooled Allocation**: Reduces fragmentation
- **Statistics Tracking**: `Mem::GlobalStats()` tracks usage across all pools
- **Per-Pool Metrics**: Each allocator tracks in-use count and overhead

```c
size_t Mem::GlobalStats(PoolStats &stats)
{
    MemPools::GetInstance().flushMeters();
    stats.meter = &TheMeter;
    // Gather stats from all pools
    for (const auto pool: MemPools::GetInstance().pools) {
        if (pool->getStats(stats) > 0)
            ++pools_inuse;
        stats.overhead += sizeof(Allocator *);
    }
}
```

### Memory Policy

- **Separate Policy**: `mem_policy` (defined in `src/MemObject.cc`) is independent from disk cache policy
- **Configuration**: Set via `memory_replacement_policy` directive
- **Hot Objects**: Frequently accessed objects are kept in memory for fast access

### Memory Hierarchy

```
Request → In Memory? → Yes → Serve from RAM (fastest)
              ↓ No
         On Disk? → Yes → Load to Memory → Serve from RAM
              ↓ No
         Fetch from Origin → Store to Disk → Load to Memory → Serve
```

When memory is full:
1. Memory replacement policy selects victim
2. Victim is evicted from memory (but may remain on disk)
3. New object is loaded into freed memory

---

## Key Performance Features

### 1. Efficient Eviction
- **LRU**: O(1) operations - ideal for simple workloads
- **Heap**: O(log n) operations - better for complex scenarios

### 2. Smart Validation
- ETag-based revalidation minimizes bandwidth
- 304 Not Modified responses avoid re-downloading unchanged content

### 3. Collapsed Forwarding
- Prevents duplicate origin requests
- Multiple clients share single backend fetch
- Significantly reduces origin load during cache misses

### 4. Memory Hierarchy
- Hot objects in RAM for fastest access
- Warm objects on disk for capacity
- Intelligent promotion/demotion based on access patterns

### 5. Pluggable Policies
- Configurable replacement strategies
- Different policies for memory vs. disk
- Adaptable to various workload characteristics

---

## Configuration Example

```conf
# Cache replacement policy for disk cache
cache_replacement_policy heap GDSF

# Memory replacement policy for hot objects
memory_replacement_policy heap GDSF

# Average object size for capacity planning
store_avg_object_size 13 KB

# Enable collapsed forwarding
collapsed_forwarding on

# Maximum cache size
cache_dir ufs /var/spool/squid 10000 16 256

# Memory cache size
cache_mem 256 MB
```

---

## Summary

Squid's architecture as a download service is built on:

1. **Flexible eviction policies** that can be tuned for different workloads
2. **Efficient ETag handling** that minimizes bandwidth usage
3. **Sophisticated storage management** with memory and disk tiers
4. **Optimized memory consumption** through pooling and intelligent caching

These features combine to make Squid highly efficient for caching and download services, with intelligent resource management, minimal origin load, and optimized memory usage.