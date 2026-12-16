#pragma once

#include <cstddef>

namespace DB::QueryPlanOptimizations
{

/// The planner estimates work in read-row units. Scale the point estimates
/// per mark when comparing the alternative layouts used by `EXPLAIN WHATIF`.
struct GroupByProjectionCost
{
    double work_per_mark = 0;
    double base_work_per_mark = 0;

    double difference(size_t marks, size_t base_marks) const;
};

}
