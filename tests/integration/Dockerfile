# The dependency is baked into the image on purpose.
#
# A `pip install` at container start lands in the container's writable layer,
# which the tooling container -- built from the image -- cannot see. ty then
# reports "Cannot resolve imported module" and the whole suite fails for a
# reason that has nothing to do with rift. M0 hit exactly this.
FROM python:3.11-slim

RUN pip install --no-cache-dir requests==2.32.3
