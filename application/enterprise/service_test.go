package enterprise

import (
	"context"
	"testing"
	"time"

	"ms-vehitrack/domain/entities"
)

type stubEnterpriseStore struct {
	lastVehicle  entities.EnterpriseVehicleCommand
	lastAssign   [2]string
	lastUnassign string
}

func (s *stubEnterpriseStore) DashboardKPIs(context.Context, string, string, string, *time.Time, *time.Time) (*entities.EnterpriseDashboardKPIs, error) {
	return nil, nil
}
func (s *stubEnterpriseStore) FinancialSummary(context.Context, string, string, string, string) (*entities.EnterpriseFinancialSummary, error) {
	return nil, nil
}
func (s *stubEnterpriseStore) UpsertVehicle(_ context.Context, _, _, _ string, vehicle entities.EnterpriseVehicleCommand) (*entities.EnterpriseVehicle, error) {
	s.lastVehicle = vehicle
	return &entities.EnterpriseVehicle{ID: "11111111-1111-1111-1111-111111111111", Plate: vehicle.Plate, Status: vehicle.Status}, nil
}
func (s *stubEnterpriseStore) ListVehicles(context.Context, string, string, string, entities.EnterpriseVehicleFilter) (*entities.EnterprisePage[entities.EnterpriseVehicle], error) {
	return nil, nil
}
func (s *stubEnterpriseStore) UpdateVehicleStatus(context.Context, string, string, string, string, string, string) (*entities.EnterpriseVehicle, error) {
	return nil, nil
}
func (s *stubEnterpriseStore) AssignDriverVehicle(_ context.Context, _, _, _, driverID, vehicleID string) (*entities.EnterpriseDriverVehicleAssignment, error) {
	s.lastAssign = [2]string{driverID, vehicleID}
	vid := vehicleID
	return &entities.EnterpriseDriverVehicleAssignment{DriverID: driverID, VehicleID: &vid}, nil
}
func (s *stubEnterpriseStore) UnassignDriverVehicle(_ context.Context, _, _, _, driverID string) (*entities.EnterpriseDriverVehicleAssignment, error) {
	s.lastUnassign = driverID
	return &entities.EnterpriseDriverVehicleAssignment{DriverID: driverID, Unassigned: true}, nil
}
func (s *stubEnterpriseStore) UpsertDriver(context.Context, string, string, string, entities.EnterpriseDriverCommand) (*entities.EnterpriseDriver, error) {
	return nil, nil
}
func (s *stubEnterpriseStore) ListDrivers(context.Context, string, string, string, entities.EnterpriseDriverFilter) (*entities.EnterprisePage[entities.EnterpriseDriver], error) {
	return nil, nil
}
func (s *stubEnterpriseStore) UpdateDriverAvailability(context.Context, string, string, string, entities.EnterpriseDriverAvailabilityCommand) (*entities.EnterpriseDriver, error) {
	return nil, nil
}
func (s *stubEnterpriseStore) ListServiceRequests(context.Context, string, string, string, entities.EnterpriseServiceRequestFilter) (*entities.EnterprisePage[entities.EnterpriseServiceRequest], error) {
	return nil, nil
}
func (s *stubEnterpriseStore) ChangeServiceRequestStatus(context.Context, string, string, string, entities.EnterpriseRequestStatusCommand) (*entities.EnterpriseServiceRequest, error) {
	return nil, nil
}
func (s *stubEnterpriseStore) CloseTripExpenses(context.Context, string, string, string, entities.EnterpriseTripCloseCommand) (*entities.EnterpriseTripCloseResult, error) {
	return nil, nil
}
func (s *stubEnterpriseStore) ListTrips(context.Context, string, string, string, entities.EnterpriseTripFilter) (*entities.EnterprisePage[entities.EnterpriseTrip], error) {
	return nil, nil
}
func (s *stubEnterpriseStore) ProfitabilityReport(context.Context, string, string, string, entities.EnterpriseProfitabilityFilter) (*entities.EnterpriseProfitabilityReport, error) {
	return nil, nil
}

func TestUpsertVehicle_AcceptsOptionalLocation(t *testing.T) {
	store := &stubEnterpriseStore{}
	svc := NewService(store)
	now := time.Now().UTC()
	acc := 25.0
	_, err := svc.UpsertVehicle(context.Background(), "t", "a", "u", entities.EnterpriseVehicleCommand{
		Plate: "ABC123", Type: "sedan", PassengerCapacity: 4, CostPerKMCOP: 1000, DispatchCostCOP: 0,
		Status: "disponible",
		Location: &entities.EnterpriseVehicleLocationInput{Lat: 4.65, Lon: -74.05, AccuracyM: &acc, RecordedAt: &now},
	})
	if err != nil {
		t.Fatalf("unexpected error: %v", err)
	}
	if store.lastVehicle.Location == nil || store.lastVehicle.Location.Lat != 4.65 || store.lastVehicle.Location.Lon != -74.05 {
		t.Fatalf("location not forwarded: %+v", store.lastVehicle.Location)
	}
}

func TestUpsertVehicle_RejectsInvalidLocation(t *testing.T) {
	store := &stubEnterpriseStore{}
	svc := NewService(store)
	_, err := svc.UpsertVehicle(context.Background(), "t", "a", "u", entities.EnterpriseVehicleCommand{
		Plate: "ABC123", Type: "sedan", PassengerCapacity: 4, CostPerKMCOP: 1000, DispatchCostCOP: 0,
		Status:   "disponible",
		Location: &entities.EnterpriseVehicleLocationInput{Lat: 120, Lon: -74},
	})
	if err != entities.ErrEnterpriseInvalid {
		t.Fatalf("want ErrEnterpriseInvalid, got %v", err)
	}
}

func TestAssignDriverVehicle_ValidatesIDs(t *testing.T) {
	store := &stubEnterpriseStore{}
	svc := NewService(store)
	_, err := svc.AssignDriverVehicle(context.Background(), "t", "a", "u", "bad", "11111111-1111-1111-1111-111111111111")
	if err != entities.ErrEnterpriseInvalid {
		t.Fatalf("want ErrEnterpriseInvalid, got %v", err)
	}
	driverID := "22222222-2222-2222-2222-222222222222"
	vehicleID := "33333333-3333-3333-3333-333333333333"
	_, err = svc.AssignDriverVehicle(context.Background(), "t", "a", "u", driverID, vehicleID)
	if err != nil {
		t.Fatalf("unexpected error: %v", err)
	}
	if store.lastAssign != [2]string{driverID, vehicleID} {
		t.Fatalf("assign not forwarded: %#v", store.lastAssign)
	}
}

func TestUnassignDriverVehicle_ValidatesID(t *testing.T) {
	store := &stubEnterpriseStore{}
	svc := NewService(store)
	driverID := "22222222-2222-2222-2222-222222222222"
	_, err := svc.UnassignDriverVehicle(context.Background(), "t", "a", "u", driverID)
	if err != nil {
		t.Fatalf("unexpected error: %v", err)
	}
	if store.lastUnassign != driverID {
		t.Fatalf("unassign not forwarded: %s", store.lastUnassign)
	}
}

func TestValidVehicleLocation_StaleRejected(t *testing.T) {
	stale := time.Now().UTC().Add(-48 * time.Hour)
	if validVehicleLocation(&entities.EnterpriseVehicleLocationInput{Lat: 1, Lon: 1, RecordedAt: &stale}) {
		t.Fatal("stale recorded_at should be invalid")
	}
}
