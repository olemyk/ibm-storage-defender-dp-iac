################################################################################
# Static Routes
#
# Manages static routes on the cluster via the v2 REST API (POST /network/routes).
# Each entry in var.static_routes creates one dataprotect_static_route resource.
#
# Immutability rules (all fields are ForceNew in schema):
#   interface_group     — changing destroys and recreates the route
#   destination_network — changing destroys and recreates the route
#   next_hop            — changing destroys and recreates the route
#   description         — ForceNew in schema, but the Read function does NOT sync
#                         an empty description back from the API. In practice this
#                         means changing description alone will NOT trigger a
#                         destroy+recreate on the next apply. To force a description
#                         change onto an existing route, taint the resource first:
#                           terraform taint 'dataprotect_static_route.routes["intf_group1:0.0.0.0/0"]'
#
# Routes are keyed by "<interface_group>:<destination_network>" so Terraform can
# track each route independently without relying on server-assigned IDs in
# terraform.tfvars.
#
# Example in terraform.tfvars:
#
#   static_routes = [
#     {
#       interface_group     = "intf_group1"
#       destination_network = "0.0.0.0/0"
#       next_hop            = "10.33.3.1"
#       description         = "default gateway"
#     }
#   ]
################################################################################

resource "dataprotect_static_route" "routes" {
  for_each = {
    for r in var.static_routes :
    "${r.interface_group}:${r.destination_network}" => r
  }

  interface_group     = each.value.interface_group
  destination_network = each.value.destination_network
  next_hop            = each.value.next_hop
  description         = each.value.description

  depends_on = [dataprotect_cluster.cluster]
}
