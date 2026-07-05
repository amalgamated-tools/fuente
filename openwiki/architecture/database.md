# Fuente Database System</forward-slash># Fuente Database System

## Database Structure
The Fuente system uses a relational database to store metadata about health devices and data sources. Key tables include:

1. **source_revisions**
   - Stores unique combinations of health data sources
   - Fields:
     - `id` (primary key)
     - `name` (source name)
     - `bundle_identifier` (iOS app identifier)
     - `version` (app version)
     - `operating_system_version` (device OS)</forward-slash>(REVIEWING DATABASE DESIGN)
2. **devices**
   - Tracks hardware information
3. **workouts**
   - Stores workout statistics
4. **health_records**
   - Contains individual health samples